import SwiftUI
import ImageIO
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
typealias PlatformImage = UIImage
#else
import AppKit
typealias PlatformImage = NSImage
#endif

/// Pasted / dropped images for the composer (2026-10-22). SwiftUI's TextField only takes text, so the iOS edit menu
/// hid Paste whenever the clipboard held only an image. iOS uses a UITextView subclass that offers Paste for images;
/// the Mac catches Cmd+V with an image on the pasteboard. Images go out as JPEG (max 2048 px, quality 0.8).
enum ImagePrep {
    static let maxPixels = 2048, quality = 0.8
    /// Any image data (PNG, HEIC, JPEG, TIFF...) -> downscaled JPEG.
    static func jpeg(_ data: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: maxPixels]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dst) ? out as Data : nil
    }
    static func jpeg(_ img: PlatformImage) -> Data? {
        #if os(iOS)
        guard let d = img.pngData() ?? img.jpegData(compressionQuality: 1) else { return nil }
        #else
        guard let t = img.tiffRepresentation else { return nil }
        let d = t
        #endif
        return jpeg(d)
    }
    static func image(_ d: Data) -> PlatformImage? { PlatformImage(data: d) }
    /// QA fixture: a small labeled swatch used by --qa-photosend / --qa-photo-only (simulator).
    static func qaSwatch(_ label: String = "Photo") -> Data? {
        #if os(iOS)
        let s = CGSize(width: 240, height: 160)
        let img = UIGraphicsImageRenderer(size: s).image { ctx in
            UIColor(red: 0.16, green: 0.40, blue: 0.82, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: s))
            let title = label as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: 32), .foregroundColor: UIColor.white]
            let sz = title.size(withAttributes: attrs)
            title.draw(at: CGPoint(x: (s.width - sz.width) / 2, y: (s.height - sz.height) / 2), withAttributes: attrs)
        }
        return jpeg(img)
        #else
        return nil
        #endif
    }
    /// Drag-and-drop: first image (or image file) among the providers -> JPEG.
    static func load(_ providers: [NSItemProvider], _ done: @escaping @MainActor (Data) -> Void) -> Bool {
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                p.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { d, _ in
                    if let d, let j = jpeg(d) { Task { @MainActor in done(j) } }
                }
                return true
            }
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = p.loadObject(ofClass: URL.self) { u, _ in
                    guard let u, let t = UTType(filenameExtension: u.pathExtension), t.conforms(to: .image), let d = try? Data(contentsOf: u), let j = jpeg(d) else { return }
                    Task { @MainActor in done(j) }
                }
                return true
            }
        }
        return false
    }
}

extension Image {
    init(platform img: PlatformImage) {
        #if os(iOS)
        self.init(uiImage: img)
        #else
        self.init(nsImage: img)
        #endif
    }
}

/// Small in-memory cache: bubble images by attachment URL (a sent image is seeded from its local copy).
@MainActor final class ImageCache {
    static let shared = ImageCache()
    private var m: [String: PlatformImage] = [:]
    func get(_ k: String) -> PlatformImage? { m[k] }
    func put(_ k: String, _ v: PlatformImage) { if m.count > 80 { m.removeAll() }; m[k] = v }
}

/// Image in a chat bubble: the local copy right after sending, else the ntfy attachment (authorized fetch).
struct BubbleImage: View {
    let msg: Msg
    @State private var img: PlatformImage?
    @State private var failed = false
    @ObservedObject private var night = NightMode.shared
    var body: some View {
        let _ = night.isActive
        Group {
            if let img { Image(platform: img).resizable().scaledToFit() }
            else {
                RoundedRectangle(cornerRadius: 14).fill(CT.softFill2).frame(width: 200, height: 150)
                    .overlay { if failed { Image(systemName: "photo").foregroundStyle(CT.quiet) } else { ProgressView() } }
            }
        }
        .frame(maxWidth: 260, maxHeight: 340)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .task(id: (msg.imageURL ?? "") + (msg.localImage == nil ? "" : "L")) { await load() }
    }
    private func load() async {
        if let d = msg.localImage, let i = ImagePrep.image(d) { img = i; if let u = msg.imageURL { ImageCache.shared.put(u, i) }; return }
        guard let u = msg.imageURL else { failed = true; return }
        if let c = ImageCache.shared.get(u) { img = c; return }
        if let d = await Store.shared.fetchFile(u), let i = ImagePrep.image(d) { ImageCache.shared.put(u, i); img = i } else { failed = true }
    }
}

/// Photos in the current draft, shared by typed and dictated sends.
@MainActor final class PendingAttach: ObservableObject {
    struct Attachment: Identifiable {
        let id = UUID()
        let data: Data
    }

    static let shared = PendingAttach()
    @Published private var images: [Chat: [Attachment]] = [:]

    func attachments(for chat: Chat) -> [Attachment] { images[chat] ?? [] }

    func append(_ photos: [Data], for chat: Chat) {
        guard !photos.isEmpty else { return }
        images[chat, default: []].append(contentsOf: photos.map { Attachment(data: $0) })
    }

    func remove(_ id: UUID, from chat: Chat) {
        let remaining = attachments(for: chat).filter { $0.id != id }
        images[chat] = remaining.isEmpty ? nil : remaining
    }

    func take(for chat: Chat?) -> [Data] {
        guard let chat else { return [] }
        return images.removeValue(forKey: chat)?.map(\.data) ?? []
    }

    func dropProject(_ id: String) {
        images = images.filter { $0.key.project != id }
    }
}

struct PendingImageThumb: View {
    let data: Data
    let remove: () -> Void
    @ObservedObject private var night = NightMode.shared
    var body: some View {
        ZStack(alignment: .topTrailing) {
            if let image = ImagePrep.image(data) {
                Image(platform: image).resizable().scaledToFill()
                    .frame(width: 72, height: 72).clipShape(RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
            }
            Button(action: remove) {
                Image(systemName: "xmark.circle.fill").font(.system(size: 20)).symbolRenderingMode(.palette)
                    .foregroundStyle(night.isActive ? CT.fg : Color.white, night.isActive ? CT.chipFill : Color.black.opacity(0.6))
            }
            .buttonStyle(.plain).padding(3).accessibilityLabel("Remove photo")
        }
    }
}

#if os(iOS)
/// UITextView whose edit menu offers Paste when the clipboard holds an image (SwiftUI's TextField hides it).
final class PasteTextView: UITextView {
    var onImage: ((UIImage) -> Void)?
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) && UIPasteboard.general.hasImages { return true }
        return super.canPerformAction(action, withSender: sender)
    }
    override func paste(_ sender: Any?) {
        let pb = UIPasteboard.general
        if pb.hasImages, let img = pb.image { onImage?(img); return }
        super.paste(sender)
    }
}

/// Growing composer text view (1...6 lines, then scrolls) built on PasteTextView.
struct ComposerTextView: UIViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var focused: FocusState<Bool>.Binding
    var onImage: (UIImage) -> Void
    var claude = false
    func makeUIView(context: Context) -> PasteTextView {
        let v = PasteTextView()
        v.delegate = context.coordinator
        v.font = UIFont.preferredFont(forTextStyle: .body); v.adjustsFontForContentSizeCategory = true
        v.backgroundColor = .clear; v.isScrollEnabled = false
        v.textContainerInset = .zero; v.textContainer.lineFragmentPadding = 0
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let ph = UILabel(); ph.tag = 99; ph.font = v.font; ph.textColor = .placeholderText; ph.adjustsFontForContentSizeCategory = true
        applyNightChrome(v, placeholder: ph)
        ph.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(ph)
        NSLayoutConstraint.activate([ph.leadingAnchor.constraint(equalTo: v.leadingAnchor), ph.topAnchor.constraint(equalTo: v.topAnchor)])
        return v
    }
    func updateUIView(_ v: PasteTextView, context: Context) {
        context.coordinator.p = self
        if v.text != text { v.text = text }
        // A "/" command ("$" skill) is typed exactly as is: no autocorrect, caps, smart quotes or dashes.
        let cmd = text.hasPrefix("/") || text.hasPrefix("$")
        let ac: UITextAutocorrectionType = cmd ? .no : .default
        if v.autocorrectionType != ac {
            v.autocorrectionType = ac; v.spellCheckingType = cmd ? .no : .default
            v.autocapitalizationType = cmd ? .none : .sentences
            v.smartQuotesType = cmd ? .no : .default; v.smartDashesType = cmd ? .no : .default
            if v.isFirstResponder { v.reloadInputViews() }
        }
        v.onImage = onImage
        if let ph = v.viewWithTag(99) as? UILabel { ph.text = placeholder; ph.isHidden = !text.isEmpty; applyNightChrome(v, placeholder: ph) }
        let want = focused.wrappedValue
        if want != context.coordinator.lastFocus {        // act only on SwiftUI-side changes (reply -> focus, tap away -> dismiss)
            context.coordinator.lastFocus = want
            DispatchQueue.main.async { if want { v.becomeFirstResponder() } else if v.isFirstResponder { v.resignFirstResponder() } }
        }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView v: PasteTextView, context: Context) -> CGSize? {
        let w = proposal.width ?? 300
        let line = v.font?.lineHeight ?? 20
        let fit = v.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude)).height
        let maxH = line * 6 + 2
        let scroll = fit > maxH
        if v.isScrollEnabled != scroll { DispatchQueue.main.async { v.isScrollEnabled = scroll } }
        return CGSize(width: w, height: max(line, min(fit, maxH)))
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    private func applyNightChrome(_ v: UITextView, placeholder ph: UILabel) {
        if claude && NightMode.shared.isActive {
            ph.textColor = UIColor(CT.placeholder)
            v.textColor = UIColor(CT.fg)
            v.tintColor = UIColor(CT.accent)
        } else {
            ph.textColor = .placeholderText
            v.textColor = .label
            v.tintColor = nil   // inherit window / app tint again (day/dark unchanged)
        }
    }
    final class Coordinator: NSObject, UITextViewDelegate {
        var p: ComposerTextView
        var lastFocus = false
        init(_ p: ComposerTextView) { self.p = p }
        func textViewDidChange(_ v: UITextView) { p.text = v.text; (v.viewWithTag(99) as? UILabel)?.isHidden = !v.text.isEmpty }
        func textViewDidEndEditing(_ v: UITextView) {
            if p.focused.wrappedValue { lastFocus = false; p.focused.wrappedValue = false }   // so the next "Reply" focuses again
        }
    }
}
#else
/// Mac: Cmd+V while the composer is up and the pasteboard holds an image (no text) attaches the image.
@MainActor final class MacImagePaste {
    static let shared = MacImagePaste()
    private var monitor: Any?
    var handler: ((Data) -> Void)?
    func install(_ h: @escaping (Data) -> Void) {
        handler = h
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, e.charactersIgnoringModifiers == "v",
                  let j = MacImagePaste.pasteboardImage() else { return e }
            MacImagePaste.shared.handler?(j)
            return nil
        }
    }
    func remove() { if let m = monitor { NSEvent.removeMonitor(m) }; monitor = nil; handler = nil }
    /// Image on the general pasteboard as JPEG: an image file copied in Finder, or image data with no plain text.
    static func pasteboardImage() -> Data? {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let u = urls.first(where: { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }), let d = try? Data(contentsOf: u) {
            return ImagePrep.jpeg(d)
        }
        if pb.string(forType: .string)?.isEmpty == false { return nil }
        for t in [NSPasteboard.PasteboardType.png, .tiff, NSPasteboard.PasteboardType("public.jpeg"), NSPasteboard.PasteboardType("public.heic")] {
            if let d = pb.data(forType: t) { return ImagePrep.jpeg(d) }
        }
        return nil
    }
}
#endif
