import AppKit
import SwiftUI

/// The message box: a multi-line rich-text field that grows with its text.
/// Pasted bold, italic, code and lists keep their look; what gets sent is the Markdown for it
/// (`**bold**`, `*italic*`, `` `code` ``, `- item`), which is what Claude reads best.
///
/// Return sends. Shift-Return or Option-Return starts a new line (and continues a list).
/// ⌘B / ⌘I toggle bold / italic.
struct RichInput: NSViewRepresentable {
    @Binding var markdown: String
    @Binding var height: CGFloat
    var placeholder: String
    var onSubmit: () -> Void

    static let maxLines: CGFloat = 8

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        let tv = InputTextView(usingTextLayoutManager: false)
        let size = scroll.contentSize
        tv.frame = NSRect(origin: .zero, size: size)
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.containerSize = NSSize(width: size.width, height: .greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainerInset = NSSize(width: 0, height: 2)

        tv.isRichText = true
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.drawsBackground = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.insertionPointColor = .labelColor
        tv.typingAttributes = RichText.plain
        tv.placeholder = placeholder
        tv.delegate = context.coordinator

        scroll.documentView = tv
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.resized),
                                               name: NSView.frameDidChangeNotification, object: scroll.contentView)
        context.coordinator.textView = tv
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        guard let tv = c.textView else { return }
        // The model changed the draft itself (cleared it after sending): show that.
        if markdown != c.lastMarkdown {
            tv.textStorage?.setAttributedString(NSAttributedString(string: markdown, attributes: RichText.plain))
            tv.typingAttributes = RichText.plain
            c.lastMarkdown = markdown
            tv.needsDisplay = true
            c.measure()
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: RichInput
        weak var textView: InputTextView?
        var lastMarkdown = ""

        init(_ parent: RichInput) { self.parent = parent }

        func textDidChange(_ note: Notification) {
            guard let tv = textView, let ts = tv.textStorage else { return }
            let md = RichText.markdown(from: ts)
            lastMarkdown = md
            if parent.markdown != md { parent.markdown = md }
            tv.needsDisplay = true   // placeholder
            measure()
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            let mods = NSApp.currentEvent?.modifierFlags ?? []
            if mods.contains(.shift) || mods.contains(.option) {
                textView.insertNewlineIgnoringFieldEditor(nil)
            } else {
                parent.onSubmit()
            }
            return true
        }

        @objc func resized() { measure() }

        /// Grow from one line up to `maxLines`, then scroll.
        func measure() {
            guard let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
            lm.ensureLayout(for: tc)
            let line = lm.defaultLineHeight(for: RichText.font)
            let used = lm.usedRect(for: tc).height
            let h = (min(max(used, line), line * RichInput.maxLines) + tv.textContainerInset.height * 2).rounded(.up)
            if abs(h - parent.height) > 0.5 {
                DispatchQueue.main.async { self.parent.height = h }
            }
        }
    }
}

final class InputTextView: NSTextView {
    var placeholder: String?

    /// Paste keeps bold / italic / code / links / lists, but in the panel's own font and colours.
    override func paste(_ sender: Any?) {
        let pb = NSPasteboard.general
        guard let rich = pb.readObjects(forClasses: [NSAttributedString.self])?.first as? NSAttributedString,
              rich.length > 0 else { return super.paste(sender) }
        let clean = RichText.normalize(rich)
        insertText(clean, replacementRange: selectedRange())
        typingAttributes = RichText.plain
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch (mods, event.charactersIgnoringModifiers?.lowercased()) {
        case ([.command], "b"): toggle(.bold); return true
        case ([.command], "i"): toggle(.italic); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }

    private func toggle(_ trait: NSFontDescriptor.SymbolicTraits) {
        let r = selectedRange()
        if r.length == 0 {
            let f = (typingAttributes[.font] as? NSFont) ?? RichText.font
            typingAttributes[.font] = RichText.flip(trait, on: f, to: !f.fontDescriptor.symbolicTraits.contains(trait))
            return
        }
        guard let ts = textStorage, shouldChangeText(in: r, replacementString: nil) else { return }
        var allHave = true
        ts.enumerateAttribute(.font, in: r) { v, _, _ in
            if !((v as? NSFont)?.fontDescriptor.symbolicTraits.contains(trait) ?? false) { allHave = false }
        }
        ts.beginEditing()
        ts.enumerateAttribute(.font, in: r) { v, sub, _ in
            ts.addAttribute(.font, value: RichText.flip(trait, on: (v as? NSFont) ?? RichText.font, to: !allHave), range: sub)
        }
        ts.endEditing()
        didChangeText()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, let p = placeholder else { return }
        p.draw(at: NSPoint(x: textContainerInset.width, y: textContainerInset.height),
               withAttributes: [.font: RichText.font, .foregroundColor: NSColor.placeholderTextColor])
    }
}

// MARK: - rich text ⇄ Markdown

enum RichText {
    static let font = NSFont.systemFont(ofSize: 12)
    static let mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    static var plain: [NSAttributedString.Key: Any] { [.font: font, .foregroundColor: NSColor.labelColor] }

    static func flip(_ trait: NSFontDescriptor.SymbolicTraits, on f: NSFont, to on: Bool) -> NSFont {
        var t = f.fontDescriptor.symbolicTraits
        if on { t.insert(trait) } else { t.remove(trait) }
        return NSFont(descriptor: f.fontDescriptor.withSymbolicTraits(t), size: f.pointSize) ?? f
    }

    private struct Style: Equatable {
        var bold = false, italic = false, code = false, link: URL?
    }

    private static func style(_ attrs: [NSAttributedString.Key: Any]) -> Style {
        var s = Style()
        if let f = attrs[.font] as? NSFont {
            let t = f.fontDescriptor.symbolicTraits
            s.bold = t.contains(.bold)
            s.italic = t.contains(.italic)
            s.code = t.contains(.monoSpace)
        }
        if let u = attrs[.link] as? URL { s.link = u }
        else if let str = attrs[.link] as? String { s.link = URL(string: str) }
        return s
    }

    /// Pasted text in the panel's font and colour, keeping only bold, italic, code, links and lists.
    static func normalize(_ src: NSAttributedString) -> NSAttributedString {
        let out = NSMutableAttributedString(string: src.string)
        src.enumerateAttributes(in: NSRange(location: 0, length: src.length)) { attrs, range, _ in
            let s = style(attrs)
            var base = s.code ? mono : font
            if s.bold { base = flip(.bold, on: base, to: true) }
            if s.italic { base = flip(.italic, on: base, to: true) }
            var a: [NSAttributedString.Key: Any] = [.font: base, .foregroundColor: NSColor.labelColor]
            if let u = s.link { a[.link] = u }
            if let ps = attrs[.paragraphStyle] as? NSParagraphStyle, !ps.textLists.isEmpty,
               let p = ps.mutableCopy() as? NSMutableParagraphStyle {
                p.paragraphSpacing = 0
                p.paragraphSpacingBefore = 0
                p.lineSpacing = 0
                a[.paragraphStyle] = p
            }
            out.setAttributes(a, range: range)
        }
        // Rich copies often end with a stray paragraph break.
        while out.length > 0, let last = out.string.last, last.isNewline {
            out.deleteCharacters(in: NSRange(location: out.length - 1, length: 1))
        }
        return out
    }

    /// The field's contents as Markdown.
    static func markdown(from s: NSAttributedString) -> String {
        let ns = s.string as NSString
        var lines: [String] = []
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: [.byParagraphs, .substringNotRequired]) { _, pr, _, _ in
            guard pr.length > 0 else { lines.append(""); return }
            let text = ns.substring(with: pr)
            let ps = s.attribute(.paragraphStyle, at: pr.location, effectiveRange: nil) as? NSParagraphStyle
            let depth = ps?.textLists.count ?? 0
            var prefix = ""
            var skip = 0
            if depth > 0, let m = text.range(of: #"^[\t ]*(\S+)[\t ]+"#, options: .regularExpression) {
                // NSTextList puts its marker into the text ("\t•\t", "\t1.\t"): swap it for Markdown.
                let marker = text[m].trimmingCharacters(in: .whitespaces)
                let number = marker.trimmingCharacters(in: CharacterSet(charactersIn: ".)"))
                let ordered = Int(number) != nil
                prefix = String(repeating: "  ", count: depth - 1) + (ordered ? "\(number). " : "- ")
                skip = text.utf16.distance(from: text.utf16.startIndex, to: m.upperBound.samePosition(in: text.utf16)!)
            } else if let m = text.range(of: #"^([\t ]*)[•◦▪‣⁃·][\t ]+"#, options: .regularExpression) {
                // Plain-text bullets ("• item") pasted from somewhere without list structure.
                let indent = text[m].prefix { $0 == " " || $0 == "\t" }.count
                prefix = String(repeating: "  ", count: indent > 0 ? 1 : 0) + "- "
                skip = text.utf16.distance(from: text.utf16.startIndex, to: m.upperBound.samePosition(in: text.utf16)!)
            }
            let body = s.attributedSubstring(from: NSRange(location: pr.location + skip, length: pr.length - skip))
            lines.append(prefix + inline(body))
        }
        if let last = s.string.last, last.isNewline { lines.append("") }
        return lines.joined(separator: "\n")
    }

    private static func inline(_ s: NSAttributedString) -> String {
        var runs: [(Style, String)] = []
        let ns = s.string as NSString
        s.enumerateAttributes(in: NSRange(location: 0, length: s.length)) { attrs, r, _ in
            let st = style(attrs), t = ns.substring(with: r)
            if let last = runs.last, last.0 == st { runs[runs.count - 1].1 += t } else { runs.append((st, t)) }
        }
        return runs.map { st, text in
            // Markers have to hug the words: "** bold **" isn't bold.
            let core = text.trimmingCharacters(in: .whitespaces)
            guard !core.isEmpty else { return text }
            let lead = String(text.prefix { $0 == " " || $0 == "\t" })
            let trail = String(text.reversed().prefix { $0 == " " || $0 == "\t" })
            var out = core
            if st.code { out = "`\(out)`" }
            else {
                if st.italic { out = "*\(out)*" }
                if st.bold { out = "**\(out)**" }
            }
            if let u = st.link { out = "[\(out)](\(u.absoluteString))" }
            return lead + out + trail
        }.joined()
    }

    /// Markdown for a transcript bubble: bold, italic, code and links rendered, list markers as bullets.
    static func display(_ md: String) -> AttributedString {
        let lines = md.components(separatedBy: "\n").map { line -> String in
            var l = line.replacingOccurrences(of: #"^(\s*)[-*+][ \t]+"#, with: "$1•  ", options: .regularExpression)
            l = l.replacingOccurrences(of: #"^#{1,6}[ \t]+(.+)$"#, with: "**$1**", options: .regularExpression)
            return l
        }
        let text = lines.joined(separator: "\n")
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: opts)) ?? AttributedString(md)
    }
}
