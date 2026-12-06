import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - Project files browser (2026-11-19 "should agents app have a file explorer so I can see any files from the project directory?")
// Read-only. Same PC service, transport, roots and denylist as the file links (FileRefs.swift / agents_file_reader.py):
// op "list" (one folder) and op "search" (names, recursive, server-side, capped at 200). Tapping a file opens FileViewer.
// Native NavigationStack(path:) for folder pushes + swipe-back; own header (title, breadcrumb, search, sort) so every
// pixel is a CT token: the system nav bar / search bar / List chrome are cool gray, which breaks the night no-blue rule.

struct FileEntry: Decodable, Identifiable, Hashable {
    var name: String
    var path: String
    var dir: Bool
    var size: Int?
    var mtime: Double?
    var id: String { path }
}

struct FileListing: Decodable {
    var ok: Bool
    var kind: String?
    var dir: String?
    var entries: [FileEntry]?
    var total: Int?
    var truncated: Int?
    var error: String?
    var detail: String?
}

enum FilesSort: String, CaseIterable, Identifiable {
    case name = "Name", newest = "Newest", size = "Size"
    var id: String { rawValue }
}

@MainActor final class FilesPresenter: ObservableObject {
    static let shared = FilesPresenter()
    @Published var open = false
    var startDir: String? = nil
    var startQuery = ""
    static var qaOpened = false
}

@MainActor final class FileBrowserStore {
    static let shared = FileBrowserStore()
    nonisolated static let roots = [#"/path/to/project"#, #"D:\gate_bench"#]
    nonisolated static var demo: Bool { CommandLine.arguments.contains("--demo-files") }
    private var cache: [String: (Date, FileListing)] = [:]

    func list(_ dir: String?, fresh: Bool = false) async throws -> FileListing {
        let key = dir ?? ""
        if !fresh, let (t, l) = cache[key], Date().timeIntervalSince(t) < 60 { return l }
        let l = Self.demo ? Self.demoList(dir) : try await ask(["op": "list", "dir": key])
        if l.ok { cache[key] = (Date(), l) }
        return l
    }
    func search(_ q: String, in dir: String?) async throws -> FileListing {
        if Self.demo { return Self.demoSearch(q) }
        return try await ask(["op": "search", "q": q, "dir": dir ?? ""])
    }
    private func ask(_ body: [String: Any]) async throws -> FileListing {
        var b = body; b["id"] = UUID().uuidString.lowercased()
        for attempt in 0..<2 {
            do {
                let (m, d) = try await FileFetch.roundTrip(b)
                if !m.ok { return FileListing(ok: false, error: m.error, detail: m.detail) }
                return try JSONDecoder().decode(FileListing.self, from: d)
            } catch {
                if attempt == 0 { _ = await Store.shared.discover(); b["id"] = UUID().uuidString.lowercased(); continue }
                throw error
            }
        }
        throw FileFetch.Timeout()
    }

    // ---- fixtures (--demo-files [docs|search]): canned PC listing, no network ----
    nonisolated static let demoNow = Date(timeIntervalSince1970: 1795064400)          // 2026-11-19 12:20 UTC+8
    nonisolated static func e(_ dir: String, _ n: String, _ isDir: Bool = false, _ size: Int? = nil, ago: Double) -> FileEntry {
        FileEntry(name: n, path: dir + "\\" + n, dir: isDir, size: isDir ? nil : size, mtime: demoNow.timeIntervalSince1970 - ago)
    }
    nonisolated static func demoList(_ dir: String?) -> FileListing {
        let p = roots[0], g = roots[1]
        guard let dir else {
            return FileListing(ok: true, kind: "list", dir: "", entries: [
                FileEntry(name: "project", path: p, dir: true, size: nil, mtime: demoNow.timeIntervalSince1970 - 300),
                FileEntry(name: "gate_bench", path: g, dir: true, size: nil, mtime: demoNow.timeIntervalSince1970 - 1800)], total: 2, truncated: 0)
        }
        let d = p + "\\docs"
        let ents: [FileEntry]
        if dir == d {
            ents = [e(d, "GPUsRIdle.md", false, 69_450, ago: 3_900), e(d, "OPEN_ITEMS.md", false, 22_820, ago: 600),
                    e(d, "known_issues.md", false, 41_210, ago: 7_200), e(d, "agent_failures.md", false, 18_004, ago: 86_400),
                    e(d, "PLAN.md", false, 9_870, ago: 20_000), e(d, "notes", true, ago: 30_000),
                    e(d, "daily", true, ago: 4_000), e(d, "contracts", true, ago: 200_000), e(d, "train_fusion.png", false, 412_000, ago: 50_000),
                    e(d, "reflib_report.pdf", false, 1_204_000, ago: 300_000)]
        } else {
            ents = [e(p, "docs", true, ago: 600), e(p, "agent_mail", true, ago: 60), e(p, "src", true, ago: 9_000),
                    e(p, "core", true, ago: 40_000), e(p, "scripts", true, ago: 12_000), e(p, "services", true, ago: 70_000),
                    e(p, "AGENTS.md", false, 14_220, ago: 2_400), e(p, "CLAUDE.md", false, 6_310, ago: 90_000),
                    e(p, "README.md", false, 3_102, ago: 900_000), e(p, "requirements.txt", false, 812, ago: 2_000_000),
                    e(p, "Resume AI Sessions.cmd", false, 1_204, ago: 400_000)]
        }
        return FileListing(ok: true, kind: "list", dir: dir, entries: ents, total: ents.count, truncated: 0)
    }
    nonisolated static func demoSearch(_ q: String) -> FileListing {
        let p = roots[0]
        let ents = [e(p + "\\docs", "OPEN_ITEMS.md", false, 22_820, ago: 600),
                    e(p + "\\agent_mail\\claude\\inbox", "20261119T0830Z_codex_open-items-sweep.md", false, 2_310, ago: 14_000),
                    e(p + "\\scripts\\agents", "open_items_check.py", false, 4_870, ago: 100_000),
                    e(roots[1] + "\\filereader", "agents_file_reader.py", false, 21_500, ago: 1_200)]
        return FileListing(ok: true, kind: "search", dir: "", entries: ents, total: ents.count, truncated: 0)
    }
}

// MARK: - Presentation host (RootTabs): the chat "…" menu sets FilesPresenter.shared.open

struct FilesHost: ViewModifier {
    @ObservedObject private var fp = FilesPresenter.shared
    func body(content: Content) -> some View {
        content
            #if os(iOS)
            .fullScreenCover(isPresented: $fp.open) { FileBrowser(startDir: fp.startDir, startQuery: fp.startQuery, close: { fp.open = false }) }
            #else
            .sheet(isPresented: $fp.open) { FileBrowser(startDir: fp.startDir, startQuery: fp.startQuery, close: { fp.open = false }) }
            #endif
            .onAppear {
                // Fixture: --demo-files [docs|search] (canned listing). QA/e2e: --qa-open-files [dir] [--qa-files-search q] (real PC).
                let a = CommandLine.arguments
                guard !FilesPresenter.qaOpened else { return }
                func arg(_ k: String) -> String? {
                    guard let i = a.firstIndex(of: k) else { return nil }
                    return a.indices.contains(i + 1) && !a[i + 1].hasPrefix("--") ? a[i + 1] : ""
                }
                var dir: String? = nil, q = ""
                if let v = arg("--demo-files") {
                    if v == "docs" { dir = FileBrowserStore.roots[0] + "\\docs" } else if v == "project" { dir = FileBrowserStore.roots[0] }
                    else if v == "search" { q = "open items" }
                } else if let v = arg("--qa-open-files") {
                    dir = v.isEmpty ? nil : v; q = arg("--qa-files-search") ?? ""
                } else { return }
                FilesPresenter.qaOpened = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { fp.startDir = dir; fp.startQuery = q; fp.open = true }
            }
    }
}

extension View {
    func filesHost() -> some View { modifier(FilesHost()) }
}

// MARK: - Browser

struct FileBrowser: View {
    var startDir: String? = nil
    var startQuery = ""
    var close: () -> Void
    @State private var path: [String] = []
    @State private var query = ""
    @AppStorage("filesSort") private var sortRaw = FilesSort.name.rawValue
    @ObservedObject private var night = NightMode.shared
    @FocusState private var searchFocused: Bool

    private var current: String? { path.last }
    private var sort: FilesSort { FilesSort(rawValue: sortRaw) ?? .name }

    var body: some View {
        let _ = night.isActive
        VStack(alignment: .leading, spacing: 0) {
            titleBar
            crumbs
            searchRow
            Divider().overlay(CT.border)
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                NavigationStack(path: $path) {
                    FolderPage(dir: nil, sort: sort, push: push)
                        .navigationDestination(for: String.self) { d in FolderPage(dir: d, sort: sort, push: push) }
                }
                #if os(iOS)
                .background(InteractivePopEnabler())                 // left-edge swipe pops one folder, as in Files
                #endif
            } else {
                SearchResults(query: query, scope: current, sort: sort, push: { d in query = ""; searchFocused = false; jump(to: d) })
            }
        }
        .background(CT.bg.ignoresSafeArea())
        .tint(CT.link)
        .fileRefHost()                                    // tap a file -> FileViewer on top (same viewer as the chat links)
        .onAppear {
            if let d = startDir { jump(to: d) }
            if !startQuery.isEmpty { query = startQuery }
        }
        #if os(macOS)
        .frame(minWidth: 680, minHeight: 620)
        #endif
        .accessibilityIdentifier("fileBrowser")
    }

    private func push(_ d: String) { path.append(d) }
    /// Rebuild the stack for a folder (breadcrumb tap / search hit): one pushed page per level under its root.
    private func jump(to d: String?) {
        guard let d, let root = FileBrowserStore.roots.first(where: { d.lowercased() == $0.lowercased() || d.lowercased().hasPrefix($0.lowercased() + "\\") }) else { path = []; return }
        var out = [root], cur = root
        for c in d.dropFirst(root.count).split(separator: "\\") { cur += "\\" + c; out.append(cur) }
        path = out
    }

    private var titleBar: some View {
        HStack(spacing: 14) {
            if !path.isEmpty {
                Button { path.removeLast() } label: {
                    Image(systemName: "chevron.left").font(CT.body.weight(.semibold)).foregroundStyle(CT.link)
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("Back")
            }
            Spacer(minLength: 0)
            Text(current.map(Self.leaf) ?? "Project files").font(CT.body.weight(.semibold)).foregroundStyle(CT.fg)
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            sortMenu
            Button(action: close) { Text("Done").font(CT.body.weight(.semibold)).foregroundStyle(CT.link) }
                .buttonStyle(.plain).keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 6)
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort by", selection: $sortRaw) {
                ForEach(FilesSort.allCases) { s in Text(s.rawValue).tag(s.rawValue) }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down").font(CT.body).foregroundStyle(CT.link)
                .frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).fixedSize()
        .accessibilityLabel("Sort")
    }

    /// Files › project › docs: every crumb pops straight back to that folder.
    private var crumbs: some View {
        ScrollViewReader { sp in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    crumb("Files", isLast: path.isEmpty) { path = [] }.id(-1)
                    ForEach(Array(path.enumerated()), id: \.offset) { i, d in
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(CT.dim)
                        crumb(Self.leaf(d), isLast: i == path.count - 1) { path = Array(path.prefix(i + 1)) }.id(i)
                    }
                }
                .padding(.horizontal, 16)
            }
            .onChange(of: path) { withAnimation { sp.scrollTo(path.count - 1, anchor: .trailing) } }
        }
        .padding(.bottom, 8)
    }
    private func crumb(_ s: String, isLast: Bool, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            Text(s).font(CT.meta.weight(isLast ? .semibold : .regular)).foregroundStyle(isLast ? CT.fg : CT.link).lineLimit(1)
        }
        .buttonStyle(.plain).disabled(isLast)
    }

    private var searchRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(CT.meta).foregroundStyle(CT.muted)
            TextField("", text: $query, prompt: Text(current.map { "Search in \(Self.leaf($0))" } ?? "Search all project files").foregroundStyle(CT.dim))
                .textFieldStyle(.plain).font(CT.meta).foregroundStyle(CT.fg)
                .focused($searchFocused).autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never).submitLabel(.search)
                #endif
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").font(CT.meta).foregroundStyle(CT.muted) }
                    .buttonStyle(.plain).accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10).fill(CT.chipFill))
        .padding(.horizontal, 16).padding(.bottom, 10)
    }

    static func leaf(_ p: String) -> String { p.split(separator: "\\").last.map(String.init) ?? p }
}

// MARK: - One folder

private struct FolderPage: View {
    let dir: String?
    let sort: FilesSort
    let push: (String) -> Void
    @State private var listing: FileListing?
    @State private var failed: String?
    @State private var loading = true
    @Environment(\.openURL) private var openURL
    static var qaTapped = false
    var body: some View {
        Group {
            if let l = listing, l.ok {
                let ents = FileRows.sorted(l.entries ?? [], sort, foldersFirst: true)
                if ents.isEmpty {
                    FileRows.note(icon: "folder", "This folder is empty.")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(ents) { e in FileRow(e: e, showPath: false, push: push) }
                            if let t = l.truncated, t > 0 {
                                Text("Showing the \(ents.count) newest of \(l.total ?? ents.count) items. Search to find the rest.")
                                    .font(CT.meta).foregroundStyle(CT.muted).padding(16)
                            }
                        }
                    }
                    .refreshable { await load(fresh: true) }
                }
            } else if let l = listing, !l.ok {
                FileRows.note(icon: "questionmark.folder", l.error == "not_found" ? "This folder isn't available on the PC." : "The PC couldn't list this folder. \(l.detail ?? "")") {
                    Button("Try again") { Task { await load(fresh: true) } }.foregroundStyle(CT.link)
                }
            } else if let f = failed {
                FileRows.note(icon: "wifi.exclamationmark", f) {
                    Button("Try again") { Task { await load(fresh: true) } }.foregroundStyle(CT.link)
                }
            } else {
                VStack(spacing: 10) { ProgressView().tint(CT.muted); Text("Loading from the PC…").font(CT.meta).foregroundStyle(CT.muted) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(CT.bg.ignoresSafeArea())
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)                // the browser header above is the only chrome (night: no gray glass)
        #else
        .navigationBarBackButtonHidden(true)                  // macOS: the header's chevron + breadcrumb are the back navigation
        .toolbar(.hidden, for: .automatic)
        #endif
        .task(id: dir ?? "") { await load(fresh: false) }
    }
    private func load(fresh: Bool) async {
        if listing == nil { loading = true }
        do { listing = try await FileBrowserStore.shared.list(dir, fresh: fresh); failed = nil }
        catch { if listing == nil { failed = "Can't reach the PC right now. Check that the PC is on and try again." } }
        loading = false
        // QA / Mac e2e: --qa-files-tap <name> taps that row once (same action as a finger tap: openURL -> FileViewer).
        let a = CommandLine.arguments
        if !Self.qaTapped, let i = a.firstIndex(of: "--qa-files-tap"), a.indices.contains(i + 1),
           let e = listing?.entries?.first(where: { $0.name == a[i + 1] }) {
            Self.qaTapped = true
            try? await Task.sleep(for: .milliseconds(600))
            if e.dir { push(e.path) } else { openURL(FileRefs.url(e.name, path: e.path)) }
        }
    }
}

// MARK: - Search (server-side, recursive, capped)

private struct SearchResults: View {
    let query: String
    let scope: String?
    let sort: FilesSort
    let push: (String) -> Void
    @State private var res: FileListing?
    @State private var failed: String?
    @State private var busy = false
    var body: some View {
        Group {
            if let r = res, r.ok {
                let ents = sort == .name ? (r.entries ?? []) : FileRows.sorted(r.entries ?? [], sort, foldersFirst: false)   // Name keeps the server's best-match order
                if ents.isEmpty {
                    FileRows.note(icon: "magnifyingglass", "No file names match \u{201C}\(query)\u{201D}\(scope.map { " in \(FileBrowser.leaf($0))" } ?? "").")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            Text(summary(r, ents.count)).font(CT.meta).foregroundStyle(CT.muted).padding(.horizontal, 16).padding(.vertical, 8)
                            ForEach(ents) { e in FileRow(e: e, showPath: true, push: push) }
                        }
                    }
                }
            } else if let r = res, !r.ok {
                FileRows.note(icon: "exclamationmark.magnifyingglass", "The PC couldn't search. \(r.detail ?? r.error ?? "")")
            } else if let f = failed {
                FileRows.note(icon: "wifi.exclamationmark", f)
            } else {
                VStack(spacing: 10) { ProgressView().tint(CT.muted); Text("Searching on the PC…").font(CT.meta).foregroundStyle(CT.muted) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: "\(scope ?? "")|\(query)") {
            try? await Task.sleep(for: .milliseconds(FileBrowserStore.demo ? 0 : 350))        // debounce typing
            guard !Task.isCancelled else { return }
            let q = query.trimmingCharacters(in: .whitespaces)
            do { let r = try await FileBrowserStore.shared.search(q, in: scope); if !Task.isCancelled { res = r; failed = nil } }
            catch { if !Task.isCancelled { failed = "Can't reach the PC right now. Check that the PC is on and try again." } }
        }
    }
    private func summary(_ r: FileListing, _ n: Int) -> String {
        let total = r.total ?? n
        let place = scope.map { "in \(FileBrowser.leaf($0))" } ?? "in the project folders"
        return total > n ? "Top \(n) of \(total) matches \(place)" : "\(n) match\(n == 1 ? "" : "es") \(place)"
    }
}

// MARK: - Rows

private struct FileRow: View {
    let e: FileEntry
    let showPath: Bool
    let push: (String) -> Void
    @Environment(\.openURL) private var openURL
    var body: some View {
        Button {
            if e.dir { push(e.path) } else { openURL(FileRefs.url(e.name, path: e.path)) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: FileRows.icon(e)).font(.system(size: 18)).foregroundStyle(e.dir ? CT.accent : CT.muted)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(e.name).font(CT.body).foregroundStyle(CT.fg).lineLimit(1).truncationMode(.middle)
                    Text(FileRows.detail(e, showPath: showPath)).font(CT.meta).foregroundStyle(CT.dim).lineLimit(1).truncationMode(.head)
                }
                Spacer(minLength: 0)
                if e.dir { Image(systemName: "chevron.right").font(CT.chevron).foregroundStyle(CT.dim) }
            }
            .padding(.horizontal, 16).padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button { copyToClipboard(e.path) } label: { Label("Copy path", systemImage: "doc.on.doc") }
        }
        .accessibilityIdentifier(e.dir ? "folderRow" : "fileRow")
        Rectangle().fill(CT.border).frame(height: 0.5).padding(.leading, 54)
    }
}

enum FileRows {
    static func sorted(_ a: [FileEntry], _ s: FilesSort, foldersFirst: Bool) -> [FileEntry] {
        a.sorted { x, y in
            if foldersFirst && s == .name && x.dir != y.dir { return x.dir }
            switch s {
            case .name: return x.name.localizedStandardCompare(y.name) == .orderedAscending
            case .newest: return (x.mtime ?? 0) > (y.mtime ?? 0)
            case .size: return (x.size ?? -1) > (y.size ?? -1)
            }
        }
    }
    static func icon(_ e: FileEntry) -> String {
        if e.dir { return "folder.fill" }
        switch (e.name as NSString).pathExtension.lowercased() {
        case "md", "markdown", "txt", "rst": return "doc.text"
        case "py", "swift", "js", "ts", "tsx", "jsx", "c", "h", "cpp", "hpp", "cu", "rs", "go", "java", "kt", "ml", "reflib", "sh", "ps1", "cmd", "bat", "sql", "lua", "jl", "r": return "chevron.left.forwardslash.chevron.right"
        case "json", "jsonl", "yml", "yaml", "toml", "ini", "cfg", "conf", "xml", "plist": return "curlybraces"
        case "csv", "tsv", "parquet", "feather", "xlsx", "xls", "db", "sqlite", "sqlite3", "duckdb": return "tablecells"
        case "png", "jpg", "jpeg", "gif", "webp", "bmp", "heic", "tif", "tiff", "svg": return "photo"
        case "pdf": return "doc.richtext"
        case "log", "out", "err": return "list.bullet.rectangle"
        case "zip", "gz", "tgz", "7z", "tar": return "archivebox"
        case "mp3", "wav", "m4a": return "waveform"
        case "mp4", "mov": return "film"
        default: return "doc"
        }
    }
    static func detail(_ e: FileEntry, showPath: Bool) -> String {
        var parts: [String] = []
        if showPath {
            var p = e.path.split(separator: "\\").dropLast().joined(separator: "\\")
            for r in FileBrowserStore.roots where p.lowercased().hasPrefix(r.lowercased()) { p = FileBrowser.leaf(r) + String(p.dropFirst(r.count)) }
            parts.append(p)
        }
        if let s = e.size, !e.dir { parts.append(FileViewer.size(s)) }
        if let t = e.mtime { parts.append(when(Date(timeIntervalSince1970: t))) }
        return parts.joined(separator: " · ")
    }
    static func when(_ d: Date) -> String {
        let now = FileBrowserStore.demo ? FileBrowserStore.demoNow : Date()
        let cal = Calendar.current
        if cal.isDate(d, inSameDayAs: now) { return d.formatted(date: .omitted, time: .shortened) }
        if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(d, inSameDayAs: y) { return "Yesterday " + d.formatted(date: .omitted, time: .shortened) }
        if cal.component(.year, from: d) == cal.component(.year, from: now) { return d.formatted(.dateTime.month(.abbreviated).day()) }
        return d.formatted(.dateTime.month(.abbreviated).day().year())
    }
    static func note(icon: String, _ s: String) -> some View { note(icon: icon, s) { EmptyView() } }
    static func note<A: View>(icon: String, _ s: String, @ViewBuilder _ extra: () -> A) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: icon).font(.title2).foregroundStyle(CT.muted)
            Text(s).font(CT.body).foregroundStyle(CT.fg)
            extra()
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
    }
}
