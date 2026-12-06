import SwiftUI
import MarkdownUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif


/// Night palette for the group Claude theme. Light/dark hexes in `dyn` stay byte-identical.
/// `--demo-group` forces night off unless `--night` is also passed, so existing fixtures stay unchanged.
final class NightMode: ObservableObject {
    static let shared = NightMode()
    static let appearanceKey = "nightAppearance"
    static let bedtimeHourKey = "bedtimeHour"
    static let bedtimeMinuteKey = "bedtimeMinute"
    static let untilHourKey = "nightUntilHour"
    static let untilMinuteKey = "nightUntilMinute"

    @Published private(set) var isActive = false
    private var timer: Timer?
    private var started = false

    private init() { recompute() }

    func start() {
        if started { return }
        started = true
        recompute()
        let t = Timer(timeInterval: 30, repeats: true) { _ in
            Task { @MainActor in NightMode.shared.recompute() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func recompute() {
        let next: Bool
        if CommandLine.arguments.contains("--demo-group") || CommandLine.arguments.contains("--demo-files") {
            next = CommandLine.arguments.contains("--night")
        } else {
            switch UserDefaults.standard.string(forKey: Self.appearanceKey) ?? "auto" {
            case "off": next = false
            case "on":  next = true
            default:    next = Self.inAutoWindow(Date())
            }
        }
        if next != isActive { isActive = next }
    }

    /// Auto: on from one hour before bedtime until morning end, wrapping midnight if needed.
    static func inAutoWindow(_ now: Date, calendar: Calendar = .current,
                             bedtimeHour: Int? = nil, bedtimeMinute: Int? = nil,
                             untilHour: Int? = nil, untilMinute: Int? = nil) -> Bool {
        let bedH = bedtimeHour ?? int(Self.bedtimeHourKey, 1)
        let bedM = bedtimeMinute ?? int(Self.bedtimeMinuteKey, 0)
        let endH = untilHour ?? int(Self.untilHourKey, 8)
        let endM = untilMinute ?? int(Self.untilMinuteKey, 0)
        let start = (bedH * 60 + bedM - 60 + 24 * 60) % (24 * 60)
        let until = endH * 60 + endM
        let cur = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)
        if start < until { return cur >= start && cur < until }
        return cur >= start || cur < until
    }

    static func clockDate(hour: Int, minute: Int, now: Date = Date()) -> Date {
        var c = Calendar.current.dateComponents([.year, .month, .day], from: now)
        c.hour = hour; c.minute = minute; c.second = 0
        return Calendar.current.date(from: c) ?? now
    }

    private static func int(_ key: String, _ fallback: Int) -> Int {
        if UserDefaults.standard.object(forKey: key) == nil { return fallback }
        return UserDefaults.standard.integer(forKey: key)
    }

    /// Boundary tests for the Auto window. Returns failure strings (empty = all passed).
    static func windowSelfTest() -> [String] {
        var fail: [String] = []
        func t(_ h: Int, _ m: Int) -> Date {
            Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 17, hour: h, minute: m))!
        }
        // Default: bedtime 1:00, until 8:00 → on [00:00, 08:00).
        let def = { (d: Date) in inAutoWindow(d, bedtimeHour: 1, bedtimeMinute: 0, untilHour: 8, untilMinute: 0) }
        for (h, m, want) in [(0,0,true),(0,30,true),(1,0,true),(7,59,true),(8,0,false),(12,0,false),(23,59,false)] {
            let got = def(t(h, m))
            if got != want { fail.append(String(format: "default %02d:%02d got %d want %d", h, m, got ? 1 : 0, want ? 1 : 0)) }
        }
        // Bedtime 23:00, until 08:00 → on [22:00, 08:00).
        let wrap = { (d: Date) in inAutoWindow(d, bedtimeHour: 23, bedtimeMinute: 0, untilHour: 8, untilMinute: 0) }
        for (h, m, want) in [(22,0,true),(23,0,true),(0,0,true),(7,59,true),(8,0,false),(21,59,false)] {
            let got = wrap(t(h, m))
            if got != want { fail.append(String(format: "wrap %02d:%02d got %d want %d", h, m, got ? 1 : 0, want ? 1 : 0)) }
        }
        return fail
    }
}

/// Claude-style group chat: every visual token (colors, fonts, radii, spacing) lives here and only here.
/// Palette tuned for Claude-like group chat (dark + light). Behavior ports come from open-source maps
/// (Claude Code architecture / Codex Apache-2.0); screenshots are QA only. ChatDisplay (CLI/Bubbles) ignores these.
enum CT {
    // MARK: Colors (light, dark)
    static var bg: Color { token(0xFAF9F5, 0x151515, 0x000000) }   // page (qa3: Claude iOS dark measured #151515)
    static var fg: Color { token(0x1F1E1D, 0xF6F6F5, 0xCC8800) }   // reply text (off-white in dark)
    static var muted: Color { token(0x6F6E68, 0x96958D, 0x9A6800) }   // step rows, subtitles, meta
    static var dim: Color { token(0xA09F98, 0x6B6A64, 0x6A4000) }   // chevrons, timestamps
    static var userBubble: Color { token(0xEFEDE5, 0x31312F, 0x1A0C00) }   // your messages
    static var codeChipBg: Color { token(0xE8E6DE, 0x262624, 0x140A00) }   // `inline code` chip fill (closer to Claude iOS dark)
    static var codeChipFg: Color { token(0x2C5DA8, 0xA8C8F5, 0xCC8800) }   // blue-tinted monospace (Claude clay/sky chip text)
    static var codeChipBorder: Color { token(0xD5D3CB, 0x4A4A46, 0x3A2000) }  // subtle chip border
    static var codeBlockBg: Color { token(0xF2F0E9, 0x262625, 0x0E0800) }
    static var link: Color { token(0x2C5DA8, 0x9DC0F5, 0xE09400) }
    static var composerFill: Color { token(0xFFFFFF, 0x1F1F1F, 0x0A0600) }
    static var border: Color { token(0xE2E0D7, 0x434343, 0x2A1800) }
    static var chipFill: Color { token(0xF0EEE6, 0x303030, 0x160C00) }   // + button, agent pill, round header buttons
    static var accent: Color { token(0xD97757, 0xD97757, 0xC06000) }   // Claude orange: status dots and phase word
    static var runningTask: Color { token(0x2F6FDB, 0x7AA5E6, 0xC08400) }   // "· 1 running task"
    static var warn: Color { token(0xB7791F, 0xE3A93E, 0xC08000) }   // "(2 failed) ⚠"
    static var toolOk: Color { token(0x3D7A4C, 0x6FBF73, 0xA07000) }   // ToolRowView success bullet
    static var toolFail: Color { token(0xC44B4B, 0xE57373, 0xD04000) }   // ToolRowView failed / error
    static var regressionRunning: Color { accent }   // "Regression test running" label
    static var regressionMeta: Color { muted }       // duration text on the regression banner
    static var sendFill: Color { accent }                    // Claude iOS orange send circle
    static var sendIcon: Color { token(0xFFFFFF, 0xFFFFFF, 0x1A0800) }
    static var sendFillDim: Color { token(0xEBC9BC, 0x5C3B2E, 0x3A1400) }   // empty draft: dimmed orange (measured #5C3B2E dark)
    static var sendIconDim: Color { token(0xFFFFFF, 0x9A8A84, 0x6A4000) }

    // MARK: Fonts
    /// Settings → Message text size (S/M/L/XL). M = platform baseline (17pt iPhone / 15pt Mac).
    static let textSizeKey = "messageTextSize"
    static var textSizeTag: String {
        let v = UserDefaults.standard.string(forKey: textSizeKey) ?? "M"
        return ["S", "M", "L", "XL"].contains(v) ? v : "M"
    }
    static var platformBody: CGFloat {
        #if os(iOS)
        17
        #else
        15
        #endif
    }
    /// Message body size in pt — drives group Claude theme and 1:1 RichText / bubbles.
    static var bodySize: CGFloat {
        switch textSizeTag {
        case "S":  return platformBody - 2
        case "L":  return platformBody + 2
        case "XL": return platformBody + 4
        default:   return platformBody
        }
    }
    static var body: Font { .system(size: bodySize) }
    static var step: Font { .system(size: bodySize - 2) }                   // "Ran 6 commands"
    static var stepDetail: Font { .system(size: bodySize - 4, design: .monospaced) }
    static var agentLabel: Font { .system(size: max(10, bodySize - 6), weight: .medium) }  // quiet multi-agent label
    static let meta       = Font.system(size: 12)
    static let title      = Font.system(size: 16, weight: .semibold)
    static let subtitle   = Font.system(size: 12)
    static let icon       = Font.system(size: 15, weight: .regular)
    static var pill: Font { .system(size: bodySize - 2.5) }                    // agent pill ("Opus 5.5  Medium" metrics)
    static let chevron    = Font.system(size: 13, weight: .regular)            // step-row ›
    static let lineSpacingEm: Double = 0.40                                  // qa3: Claude iOS line pitch 27.2pt at 17pt (measured 81.5px @3x)
    static let codeEm: Double = 0.88

    // MARK: Radii
    static let userBubbleRadius: CGFloat = 20
    static let codeBlockRadius: CGFloat = 12
    static let composerRadius: CGFloat = 24
    static let chipRadius: CGFloat = 16

    // MARK: Spacing / sizes
    static let rowGap: CGFloat = 14          // between feed items
    static let blockGap: CGFloat = 8         // between blocks of one turn
    static let paragraphGap: CGFloat = 12
    static let pagePadding: CGFloat = 16
    static let maxWidth: CGFloat = 760
    static let userLead: CGFloat = 64        // min space left of a user bubble (~80% max width on a phone)
    static let bubblePadH: CGFloat = 14
    static let bubblePadV: CGFloat = 10
    static let roundButton: CGFloat = 36
    static let stepIconSlot: CGFloat = 20     // ">_" slot so step titles align
    static let stepIconGap: CGFloat = 10
    static let replyIconGap: CGFloat = 18
    static let replyIconsTop: CGFloat = 9
    static let replyIconsBottom: CGFloat = 14
    static let stepPadTop: CGFloat = 7       // Claude iOS: ~22pt text→step row, ~29pt step row→text
    static let stepPadBottom: CGFloat = 10
    static let stepIndent: CGFloat = 5       // Claude iOS step rows sit ~5pt right of body text
    static var spinner: Color { token(0xD9A21B, 0xF7D15A, 0xC09000) }   // header ring spinner (measured)
    /// Elapsed / took clock for the regression-test banner ("3m 12s", "4m 05s"). Seconds only under a minute.
    static func durationClock(_ s: Int) -> String {
        let n = max(0, s)
        if n < 60 { return "\(n)s" }
        return "\(n / 60)m " + String(format: "%02d", n % 60) + "s"
    }
    static let runningTaskTop: CGFloat = 16
    static let pillPadH: CGFloat = 16
    static let composerPadH: CGFloat = 6
    static let composerPadTop: CGFloat = 14
    static let composerPadBottom: CGFloat = 6
    static let composerRowGap: CGFloat = 12
    static let dot: CGFloat = 6

    // MARK: Tables (measured on a real Claude iOS capture, 2026-10-27, dark @3x)
    static var tableBorder: Color { token(0xDEDCD4, 0x2F2F2E, 0x2A1800) }   // rounded outer box hairline
    static var tableRule: Color { token(0xE6E4DC, 0x2A2A2A, 0x1A1000) }   // row separators (horizontal only, no vertical rules)
    static var tableHeaderBg: Color { token(0xF3F1EA, 0x1A1A19, 0x0C0800) }   // header row fill
    static let tableRadius: CGFloat = 12
    static let tableGapTop: CGFloat = 16                     // text → table (measured 53px @3x)
    #if os(iOS)
    static let tableHairline: CGFloat = 1.0 / 3.0            // one device pixel @3x
    #else
    static let tableHairline: CGFloat = 0.5
    #endif
    static let tableCellPadH: CGFloat = 11
    static let tableCellPadTop: CGFloat = 12
    static let tableHeaderPadTop: CGFloat = 13
    static let tableCellPadBottom: CGFloat = 9.5
    static let tableHeaderPadBottom: CGFloat = 8.5
    static let tableLineSpacingEm: Double = 0.43             // cell line pitch ~83.5px @3x at 17pt (paragraphs 81.5)
    static let tableCellMaxEm: CGFloat = 6.0                 // ~102pt at 17pt: 'm12+3×total' fits, 'total 3/3 ungated' wraps at a space

    static var micRecord: Color { token(0xFF3B30, 0xFF3B30, 0xC00000) }  // Claude composer recording only; CLI keeps Color.red
    /// Night-only composer placeholder; day/dark keep system .placeholderText.
    static var placeholder: Color { rgb(0x8A5800) }
    /// Distinct agent tints for Claude-path night labels (all B = 0).
    static var agentClaude: Color { rgb(0xC04000) }   // red-amber
    static var agentCodex: Color { rgb(0xE0A000) }    // gold
    static var agentGrok: Color { rgb(0xE07000) }     // mid orange

    /// Day/dark keep system (or existing) colors so pixels stay identical; night uses amber tokens (B = 0).
    static var ink: Color { NightMode.shared.isActive ? fg : Color.primary }
    static var quiet: Color { NightMode.shared.isActive ? muted : Color.secondary }
    static var caution: Color { NightMode.shared.isActive ? warn : Color.orange }
    static var danger: Color { NightMode.shared.isActive ? toolFail : Color.red }
    static var softFill: Color { NightMode.shared.isActive ? chipFill : Color.gray.opacity(0.10) }
    static var softFill2: Color { NightMode.shared.isActive ? chipFill : Color.gray.opacity(0.20) }
    static var softStroke: Color { NightMode.shared.isActive ? border : Color.gray.opacity(0.3) }

    // MARK: helpers
    static func rgb(_ v: UInt32) -> Color {
        Color(.sRGB, red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255, opacity: 1)
    }
    static func token(_ light: UInt32, _ dark: UInt32, _ night: UInt32) -> Color {
        NightMode.shared.isActive ? rgb(night) : dyn(light, dark)
    }
    static func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
        func c(_ v: UInt32) -> (CGFloat, CGFloat, CGFloat) { (CGFloat((v >> 16) & 0xFF) / 255, CGFloat((v >> 8) & 0xFF) / 255, CGFloat(v & 0xFF) / 255) }
        let l = c(light), d = c(dark)
        #if os(iOS)
        return Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: d.0, green: d.1, blue: d.2, alpha: 1) : UIColor(red: l.0, green: l.1, blue: l.2, alpha: 1) })
        #else
        return Color(NSColor(name: nil) { a in
            a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(red: d.0, green: d.1, blue: d.2, alpha: 1) : NSColor(red: l.0, green: l.1, blue: l.2, alpha: 1)
        })
        #endif
    }
}

extension MarkdownUI.Theme {
    /// Same as claudeStyle for text inside YOUR bubble, but no margin after the last block, so the bubble is symmetric by construction.
    static var claudeBubble: Theme { claudeStyle
        .paragraph { c in c.label.relativeLineSpacing(.em(CT.lineSpacingEm)).markdownMargin(top: 0, bottom: 0) }
    }
    /// Reply text: proportional sans, generous line height, round bullets, blue-tinted code chips, rounded code cards.
    /// Computed so Settings → Message text size (CT.bodySize) is picked up on each render.
    static var claudeStyle: Theme { Theme()
        .text { ForegroundColor(CT.fg); FontSize(CT.bodySize) }
        // Inline code fallback inside MarkdownUI (lists/headings/fences). Simple paragraphs use ChipFlowText bordered chips.
        .code { FontFamilyVariant(.monospaced); FontSize(.em(CT.codeEm)); ForegroundColor(CT.codeChipFg); BackgroundColor(CT.codeChipBg) }
        .strong { FontWeight(.semibold) }
        .link { ForegroundColor(CT.link) }
        .heading1 { c in c.label.markdownMargin(top: 16, bottom: 8).markdownTextStyle { FontWeight(.semibold); FontSize(.em(1.3)) } }
        .heading2 { c in c.label.markdownMargin(top: 14, bottom: 8).markdownTextStyle { FontWeight(.semibold); FontSize(.em(1.15)) } }
        .heading3 { c in c.label.markdownMargin(top: 12, bottom: 6).markdownTextStyle { FontWeight(.semibold); FontSize(.em(1.0)) } }
        .paragraph { c in c.label.relativeLineSpacing(.em(CT.lineSpacingEm)).markdownMargin(top: 0, bottom: CT.paragraphGap) }
        .listItem { c in c.label.markdownMargin(top: .em(0.3)) }
        .bulletedListMarker { _ in
            Circle().fill(CT.fg).frame(width: 5, height: 5).relativeFrame(minWidth: .em(1.4), alignment: .center)
        }
        .codeBlock { c in
            ScrollView(.horizontal, showsIndicators: false) {
                if FileRefs.has(c.content) {
                    // File refs inside a fence: same monospace look, refs tappable (unchanged label when there are none).
                    Text(FileRefs.attributed(c.content.hasSuffix("\n") ? String(c.content.dropLast()) : c.content))
                        .font(.system(size: CT.bodySize * 0.82, design: .monospaced)).foregroundStyle(CT.fg).tint(CT.link)
                        .lineSpacing(CT.bodySize * 0.82 * 0.2)
                        .padding(14)
                } else {
                c.label.relativeLineSpacing(.em(0.2))
                    .markdownTextStyle { FontFamilyVariant(.monospaced); FontSize(.em(0.82)); ForegroundColor(CT.fg) }
                    .padding(14)
                }
            }
            .background(CT.codeBlockBg, in: RoundedRectangle(cornerRadius: CT.codeBlockRadius))
            .markdownMargin(top: 4, bottom: CT.paragraphGap)
        }
        .blockquote { c in
            c.label.padding(.leading, 12)
                .overlay(alignment: .leading) { Rectangle().fill(CT.border).frame(width: 3) }
                .markdownTextStyle { ForegroundColor(CT.muted) }
                .markdownMargin(top: 4, bottom: CT.paragraphGap)
        }
        .thematicBreak { Divider().overlay(CT.border).markdownMargin(top: 12, bottom: 12) }
        .table { ClaudeTable.table($0) }
        .tableCell { ClaudeTable.cell($0) }
    }
}

/// Claude iOS tables on MarkdownUI's own table (Grid + TableBorderStyle/TableBackgroundStyle): swipe sideways,
/// columns sized to content, cells wrap only at spaces under a max column width, bold header on a faint fill,
/// horizontal hairlines only, rounded outer hairline box. Shared by the group theme and 1:1 RichText (not CLI).
enum ClaudeTable {
    @ViewBuilder static func table(_ c: BlockConfiguration) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            c.label
                .fixedSize(horizontal: false, vertical: true)
                .markdownTableBorderStyle(.init(.insideHorizontalBorders, color: CT.tableRule, width: CT.tableHairline))
                .markdownTableBackgroundStyle(.clear)
                // Header fill spans the whole row (per-cell fills leave the Grid's column gaps showing as faint vertical lines).
                .backgroundPreferenceValue(HeaderBounds.self) { anchors in
                    GeometryReader { g in
                        CT.tableHeaderBg.frame(height: anchors.map { g[$0].maxY }.max() ?? 0)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: CT.tableRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: CT.tableRadius, style: .continuous).strokeBorder(CT.tableBorder, lineWidth: CT.tableHairline))
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .defaultScrollAnchor(qaAnchor)
        .markdownMargin(top: CT.tableGapTop, bottom: CT.paragraphGap)
    }
    /// QA only (simulator can't swipe): TABLE_QA_TRAILING=1 opens tables scrolled to the right edge. nil = normal.
    static var qaAnchor: UnitPoint? {
        #if DEBUG
        ProcessInfo.processInfo.environment["TABLE_QA_TRAILING"] == "1" ? .trailing : nil
        #else
        nil
        #endif
    }
    @ViewBuilder static func cell(_ c: TableCellConfiguration) -> some View {
        let header = c.row == 0
        c.label
            .markdownTextStyle { if header { FontWeight(.bold) } }
            .relativeLineSpacing(.em(CT.tableLineSpacingEm))
            .modifier(CellWidth(cap: CT.bodySize * CT.tableCellMaxEm, minWord: longestWord(c.content.renderPlainText(), bold: header), header: header))
            .padding(.horizontal, CT.tableCellPadH)
            .padding(.top, header ? CT.tableHeaderPadTop : CT.tableCellPadTop)
            .padding(.bottom, header ? CT.tableHeaderPadBottom : CT.tableCellPadBottom)
            .anchorPreference(key: HeaderBounds.self, value: .bounds) { header ? [$0] : [] }
            .gridCellAnchor(.topLeading)
    }
    /// Widest space-free run, so a column is never narrower than its longest word (no mid-word breaks).
    static func longestWord(_ s: String, bold: Bool) -> CGFloat {
        #if os(iOS)
        let f = UIFont.systemFont(ofSize: CT.bodySize, weight: bold ? .bold : .regular)
        #else
        let f = NSFont.systemFont(ofSize: CT.bodySize, weight: bold ? .bold : .regular)
        #endif
        return s.split(whereSeparator: { $0.isWhitespace }).map { ceil((String($0) as NSString).size(withAttributes: [.font: f]).width) + 1 }.max() ?? 0
    }
    private struct HeaderBounds: PreferenceKey {
        static let defaultValue: [Anchor<CGRect>] = []
        static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) { value += nextValue() }
    }
    private struct CellWidth: ViewModifier {
        let cap: CGFloat; let minWord: CGFloat; let header: Bool
        func body(content: Content) -> some View { CellWidthLayout(cap: Swift.max(cap, minWord), minWord: minWord, header: header) { content } }
    }
    /// Body cells: min(one-line width, cap). Header cells don't widen a column past their longest word
    /// (like Claude: 'P&L before fees $' over '+506' stacks), but use the column's width when the body made it wider.
    private struct CellWidthLayout: Layout {
        let cap: CGFloat; let minWord: CGFloat; let header: Bool
        func width(_ proposed: CGFloat?, _ s: LayoutSubview) -> CGFloat {
            let ideal = s.sizeThatFits(.unspecified).width
            guard header else { return Swift.min(ideal, cap) }
            if let p = proposed, p.isFinite, p > 0 { return Swift.min(ideal, Swift.max(Swift.min(p, cap), minWord)) }
            return Swift.min(ideal, minWord)
        }
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let s = subviews.first else { return .zero }
            let w = width(proposal.width, s)
            return CGSize(width: w, height: s.sizeThatFits(.init(width: w, height: nil)).height)
        }
        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            guard let s = subviews.first else { return }
            s.place(at: bounds.origin, anchor: .topLeading, proposal: .init(width: width(bounds.width, s), height: nil))
        }
    }
}

/// 1:1 RichText gets the same tables; CLI mode keeps MarkdownUI's default table untouched.
struct ClaudeTableStyle: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content
                .markdownBlockStyle(\.table) { ClaudeTable.table($0) }
                .markdownBlockStyle(\.tableCell) { ClaudeTable.cell($0) }
        } else {
            content
        }
    }
}
