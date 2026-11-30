import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// What the reader can do with selected text (docs/READER_V2.md "Select text").
enum SelectionAction: CaseIterable {
    case meaning, readAloud, askAI, translate
    var title: String {
        switch self { case .meaning: "Meaning"; case .readAloud: "Read aloud"; case .askAI: "Ask AI"; case .translate: "Translate" }
    }
    var icon: String {
        switch self { case .meaning: "character.book.closed"; case .readAloud: "speaker.wave.2"; case .askAI: "sparkles"; case .translate: "globe" }
    }
    static func menu(isWord: Bool) -> [SelectionAction] { isWord ? [.meaning, .readAloud, .askAI] : [.askAI, .readAloud, .translate] }
}

struct ReaderSelection {
    let text: String        // trimmed
    let raw: String         // exactly the selected characters (for reading aloud with highlights)
    let range: NSRange
    let from: Int           // paragraph numbers the selection spans
    let to: Int
    let sentence: String    // the sentence around it (context for a single word)
    let isWord: Bool
}

/// A bookmarked line: paragraph + character offset of the line in the paragraph.
struct BookmarkSpot: Hashable { let n: Int; let start: Int }

/// What the reading surface tells the screen.
struct ReaderEvents {
    var onPosition: (_ n: Int, _ offset: Double) -> Void = { _, _ in }        // scroll stopped (saved)
    var onProgress: (_ n: Int, _ offset: Double) -> Void = { _, _ in }        // while scrolling (chapter bar)
    var onScrolling: (_ active: Bool) -> Void = { _ in }
    var onLearningTap: (_ term: String) -> Void = { _ in }                // tapped a faintly underlined word
    var onSelection: (_ action: SelectionAction, _ sel: ReaderSelection) -> Void = { _, _ in }
}

/// Lets the screen ask the reading surface things (what is in the focus area, a paragraph's text…).
@MainActor
final class ReaderHandle {
    var focusScenes: () -> (Int, Int)? = { nil }
    var paragraph: (_ n: Int) -> (text: String, range: NSRange)? = { _ in nil }
    var nextScene: (_ after: Int) -> Int? = { _ in nil }
    var sceneAt: (_ location: Int) -> Int? = { _ in nil }
    /// The line resting on the reading dot: its paragraph, characters (in the book text) and text.
    var lineAtDot: () -> (n: Int, range: NSRange, text: String)? = { nil }
    /// Text the reader has selected right now (if any).
    var selection: () -> ReaderSelection? = { nil }
}

/// Continuous, non-editable book text. Scroll = read on; long-press + drag = select → actions.
/// A fixed reading line (the teal dot, `anchor` = fraction of the view height): lines come to rest on it after a
/// scroll, the spoken line sits on it while listening, and the paragraph on it is the reading position.
struct ReaderView {
    let content: BookContent
    let textSize: CGFloat
    let lineSpacing: CGFloat
    let start: ReadingPosition?
    @Binding var jumpTo: Int?
    var anchor: CGFloat                       // 0 = top of the view (focus area off)
    var band: ClosedRange<CGFloat>            // focus area, fractions of the view height
    var highlight: NSRange?                   // word being read aloud
    var follow: Bool                          // keep the highlighted word inside the focus area
    var night = false                         // true black + warm highlight
    var bookmarks: [BookmarkSpot] = []        // lines shown with a soft tint
    var learning: Set<String> = []            // words the reader is learning: faint dotted underline (code only)
    let handle: ReaderHandle
    var events: ReaderEvents

    final class Coordinator: NSObject {
        var doc: ReaderDocument?
        var size: CGFloat = 0
        var spacing: CGFloat = 0
        var events = ReaderEvents()
        var restored = false
        var lastSaved: (Int, Double)?
        var highlighted: NSRange?
        var lastProgress = Date.distantPast
        var band: ClosedRange<CGFloat> = 0...1
        var follow = false
        var spots: [BookmarkSpot] = []
        var marked: [NSRange] = []
        var markNight = false
        var learnTerms: Set<String> = []
        var learnRanges: [NSRange] = []
        var learnJob = 0

        /// Faint dotted underline under the words the reader is learning — found with a regex (simple word forms
        /// too), never in headings, applied as attributes so the layout and scroll position don't change.
        func applyLearning(_ storage: NSTextStorage, terms: Set<String>) {
            learnTerms = terms
            for r in learnRanges where NSMaxRange(r) <= storage.length {
                storage.removeAttribute(.underlineStyle, range: r)
                storage.removeAttribute(.underlineColor, range: r)
                storage.removeAttribute(.hbLearning, range: r)
            }
            learnRanges = []
            guard !terms.isEmpty, let doc else { return }
            learnJob += 1
            let job = learnJob
            let text = storage.string
            let skip = doc.headingRanges
            Task.detached(priority: .utility) {
                let found = Self.findLearning(in: text, terms: terms, skip: skip)
                await MainActor.run {
                    guard job == self.learnJob, storage.length == (text as NSString).length else { return }
                    let style = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue
                    for (r, term) in found {
                        storage.addAttributes([.underlineStyle: style,
                                               .underlineColor: PlatformColor(hex: 0x7FC4B8, alpha: 0.55),
                                               .hbLearning: term], range: r)
                    }
                    self.learnRanges = found.map(\.0)
                }
            }
        }

        nonisolated static func findLearning(in text: String, terms: Set<String>, skip: [NSRange]) -> [(NSRange, String)] {
            func esc(_ s: String) -> String { NSRegularExpression.escapedPattern(for: s) }
            var out: [(NSRange, String)] = []
            let ns = text as NSString
            for term in terms.sorted(by: { $0.count > $1.count }) {
                let parts = term.split(separator: " ").map(String.init)
                guard let first = parts.first, first.count >= 2 else { continue }
                // first word: + s/es/ed/d/ing/ly/er/est, and the dropped-e forms (decide → deciding)
                var head = esc(first) + "(?:s|es|ed|d|ing|ly|er|est)?"
                if first.hasSuffix("e"), first.count > 3 { head = "(?:\(head)|\(esc(String(first.dropLast())))(?:ing|ed|er|est))" }
                let rest = parts.dropFirst().map { "\\s+" + esc($0) }.joined()
                guard let re = try? NSRegularExpression(pattern: "\\b" + head + rest + "\\b", options: [.caseInsensitive]) else { continue }
                for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                    let r = m.range
                    if skip.contains(where: { NSIntersectionRange($0, r).length > 0 }) { continue }
                    if out.contains(where: { NSIntersectionRange($0.0, r).length > 0 }) { continue }
                    out.append((r, term))
                }
            }
            return out
        }

        /// Tint bookmarked lines (re-run when bookmarks, text or night change).
        func applyMarks(_ storage: NSTextStorage, _ layout: ReaderLayout, night: Bool) {
            for r in marked where NSMaxRange(r) <= storage.length { storage.removeAttribute(.backgroundColor, range: r) }
            marked = []
            guard let doc else { return }
            for spot in spots {
                guard let pr = doc.ranges[spot.n], pr.length > 0 else { continue }
                let loc = pr.location + min(max(0, spot.start), pr.length - 1)
                let g = layout.layoutManager.glyphIndexForCharacter(at: loc)
                var gr = NSRange()
                _ = layout.layoutManager.lineFragmentUsedRect(forGlyphAt: g, effectiveRange: &gr)
                let line = NSIntersectionRange(layout.layoutManager.characterRange(forGlyphRange: gr, actualGlyphRange: nil), pr)
                if line.length > 0 { marked.append(line) }
            }
            markNight = night
            restoreMarks(storage, in: NSRange(location: 0, length: storage.length))
            if let h = highlighted, NSMaxRange(h) <= storage.length {         // spoken word stays on top
                storage.addAttribute(.backgroundColor, value: PlatformColor(hex: night ? 0x4A3A1E : 0x2C4A44), range: h)
            }
        }

        func restoreMarks(_ storage: NSTextStorage, in r: NSRange) {
            let tint = markNight ? PlatformColor(hex: 0xE8C27A, alpha: 0.16) : PlatformColor(hex: 0x7FC4B8, alpha: 0.14)
            for m in marked {
                let i = NSIntersectionRange(m, r)
                if i.length > 0, NSMaxRange(i) <= storage.length { storage.addAttribute(.backgroundColor, value: tint, range: i) }
            }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
}

private func sideInset(_ width: CGFloat) -> CGFloat { max(Theme.sideMargin, (width - Theme.maxColumn) / 2) }

extension ReaderLayout {
    func selection(_ r: NSRange, doc: ReaderDocument) -> ReaderSelection? {
        let s = storage.string as NSString
        guard r.length > 0, NSMaxRange(r) <= s.length,
              let from = scene(at: r.location), let to = scene(at: NSMaxRange(r) - 1) else { return nil }
        let text = s.substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !text.isEmpty else { return nil }
        let isWord = !text.contains(where: { $0.isWhitespace }) && text.contains(where: { $0.isLetter })
        let sentence = doc.ranges[from].map { self.sentence(at: r.location, in: $0) } ?? text
        return ReaderSelection(text: text, raw: s.substring(with: r), range: r, from: from, to: to, sentence: sentence, isWord: isWord)
    }

    /// The text line nearest to container y: its used rect, its characters, and the visual middle of its letters.
    /// (Lines are taller than the letters for comfortable spacing, and TextKit puts that extra space ABOVE the
    /// letters — so the middle of the line box is not the middle of the text. `textMid` is: baseline − ½ x-height.)
    func line(atY y: CGFloat) -> (rect: CGRect, chars: NSRange, textMid: CGFloat)? {
        guard storage.length > 0 else { return nil }
        let p = CGPoint(x: 1, y: max(0, y))
        layoutManager.ensureLayout(forBoundingRect: CGRect(x: 0, y: max(0, y - 400), width: container.size.width, height: 800),
                                   in: container)
        let g = layoutManager.glyphIndex(for: p, in: container)
        var gr = NSRange()
        let used = layoutManager.lineFragmentUsedRect(forGlyphAt: g, effectiveRange: &gr)
        let chars = layoutManager.characterRange(forGlyphRange: gr, actualGlyphRange: nil)
        var mid = used.midY
        if chars.location < storage.length, let font = storage.attribute(.font, at: chars.location, effectiveRange: nil) as? PlatformFont {
            let frag = layoutManager.lineFragmentRect(forGlyphAt: gr.location, effectiveRange: nil)
            let baseline = frag.minY + layoutManager.location(forGlyphAt: gr.location).y   // location is relative to the fragment
            mid = baseline - font.xHeight * 0.55
        }
        return (used, chars, mid)
    }

    func lineInfo(atY y: CGFloat) -> (n: Int, range: NSRange, text: String)? {
        guard let l = line(atY: y), let n = scene(at: l.chars.location) else { return nil }
        let text = (storage.string as NSString).substring(with: l.chars).trimmingCharacters(in: .newlines)
        return (n, l.chars, text)
    }
}

// MARK: - iOS / iPadOS
#if os(iOS)
final class ReaderTextView: UITextView {
    let readerLayout: ReaderLayout
    weak var coordinator: ReaderView.Coordinator?
    var anchor: CGFloat = 0

    init() {
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        lm.allowsNonContiguousLayout = true
        let tc = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        tc.widthTracksTextView = true
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)
        readerLayout = ReaderLayout(layoutManager: lm, container: tc, storage: storage)
        super.init(frame: .zero, textContainer: tc)
        isEditable = false
        isSelectable = true
        dataDetectorTypes = []
        tintColor = UIColor(hex: 0x7FC4B8)
        backgroundColor = UIColor(hex: 0x161616)
        showsVerticalScrollIndicator = false
        alwaysBounceVertical = true
        contentInsetAdjustmentBehavior = .never
        textDragInteraction?.isEnabled = false
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Top/bottom padding lets the first and last lines reach the reading line.
    func insets(for size: CGSize) -> UIEdgeInsets {
        let top = anchor > 0 ? max(24, anchor * size.height - 20) : 24
        let bottom = anchor > 0 ? max(120, (1 - anchor) * size.height - 20) : 120
        return UIEdgeInsets(top: top, left: sideInset(size.width), bottom: bottom, right: sideInset(size.width))
    }

    override func layoutSubviews() {
        let inset = insets(for: bounds.size)
        if textContainerInset != inset { textContainerInset = inset }
        super.layoutSubviews()
        if pendingScroll != nil { DispatchQueue.main.async { [weak self] in self?.runPendingScroll() } }
    }

    /// y of the reading line in the view's frame.
    var anchorY: CGFloat { anchor > 0 ? anchor * bounds.height : 4 }

    /// The scroll offset that puts the line nearest to `target`'s reading line exactly on the dot.
    func alignedOffset(_ target: CGFloat) -> CGFloat {
        let maxY = max(0, contentSize.height - bounds.height)
        guard anchor > 0, let l = readerLayout.line(atY: target + anchorY - textContainerInset.top) else {
            return min(max(0, target), maxY)
        }
        return min(max(0, l.textMid + textContainerInset.top - anchorY), maxY)
    }

    func lineAtDot() -> (n: Int, range: NSRange, text: String)? {
        readerLayout.lineInfo(atY: contentOffset.y + anchorY - textContainerInset.top)
    }

    /// A calm glide (≈0.3 s, no bounce) that rests the nearest line on the reading dot.
    func settleOnLine(_ done: @escaping () -> Void) {
        let target = alignedOffset(contentOffset.y)
        guard abs(target - contentOffset.y) > 0.5 else { done(); return }
        UIView.animate(withDuration: 0.32, delay: 0, usingSpringWithDamping: 1, initialSpringVelocity: 0,
                       options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.contentOffset = CGPoint(x: 0, y: target)
        } completion: { _ in done() }
    }

    func currentPosition() -> (Int, Double)? {
        guard let doc = coordinator?.doc else { return nil }
        return readerLayout.position(atTopY: contentOffset.y + anchorY - textContainerInset.top, doc: doc).map { ($0.n, $0.offset) }
    }

    func focusScenes(_ band: ClosedRange<CGFloat>) -> (Int, Int)? {
        guard let doc = coordinator?.doc else { return nil }
        let y0 = contentOffset.y + band.lowerBound * bounds.height - textContainerInset.top
        let y1 = contentOffset.y + band.upperBound * bounds.height - textContainerInset.top
        guard let a = readerLayout.position(atTopY: y0, doc: doc)?.n else { return nil }
        let b = readerLayout.position(atTopY: y1, doc: doc)?.n ?? a
        return (a, max(a, b))
    }

    /// A scroll requested before the view is on screen waits until it has a window and a real size.
    private var pendingScroll: (Int, Double)?

    override func didMoveToWindow() { super.didMoveToWindow(); runPendingScroll() }

    private func runPendingScroll() {
        guard let (n, off) = pendingScroll, window != nil, bounds.height > 0 else { return }
        pendingScroll = nil
        scroll(to: n, offset: off)
    }

    /// Opening a book: hide the text, wait for the page's slide-in to settle, restore, verify, fade in.
    func restore(to n: Int, offset: Double) {
        #if DEBUG
        NSLog("HBDBG restore to %d", n)
        #endif
        alpha = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self else { return }
            self.scroll(to: n, offset: offset)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                if let (cur, _) = self.currentPosition(), cur != n { self.scroll(to: n, offset: offset) }
                UIView.animate(withDuration: 0.2) { self.alpha = 1 }
                self.coordinator?.restored = true
                self.coordinator?.progress(self, force: true)
            }
        }
    }

    private var scrollGeneration = 0

    func scroll(to n: Int, offset: Double) {
        guard window != nil, bounds.height > 0 else { pendingScroll = (n, offset); return }
        scrollGeneration += 1
        let gen = scrollGeneration
        place(n, offset)
        // UITextView may put back its last *recorded* scroll position when the jump makes it lay out more text
        // (seen with new readers: jump → back to the top). Re-check once layout settles; never fight the reader.
        for delay in [0.05, 0.3] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, gen == self.scrollGeneration, !self.isTracking, !self.isDecelerating,
                      let (cur, _) = self.currentPosition(), cur != n else { return }
                #if DEBUG
                NSLog("HBDBG re-placing ¶%d (was ¶%d)", n, cur)
                #endif
                self.place(n, offset)
            }
        }
    }

    private func place(_ n: Int, _ offset: Double) {
        guard let doc = coordinator?.doc else { return }
        // Lay out everything up to the target first: with lazy layout the book's height is only estimated.
        if let r = doc.ranges[n] ?? doc.ranges[doc.order.last { $0 <= n } ?? 0] {
            readerLayout.layoutManager.ensureLayout(forCharacterRange: NSRange(location: 0, length: NSMaxRange(r)))
        }
        layoutIfNeeded()
        guard let y = readerLayout.y(for: n, offset: offset, doc: doc) else { return }
        let target = alignedOffset(y + textContainerInset.top - anchorY)  // a line exactly on the dot
        setContentOffset(CGPoint(x: 0, y: target), animated: false)       // recorded by UITextView
        if abs(contentOffset.y - target) > 1 { var b = bounds; b.origin.y = target; bounds = b }
    }

    /// Listening: the spoken word's line glides onto the reading dot.
    func reveal(_ r: NSRange, band: ClosedRange<CGFloat>) {
        guard NSMaxRange(r) <= textStorage.length else { return }
        readerLayout.layoutManager.ensureLayout(forCharacterRange: NSRange(location: 0, length: NSMaxRange(r)))
        let rect = readerLayout.rect(of: r)
        guard let l = readerLayout.line(atY: rect.midY) else { return }
        let target = min(max(0, l.textMid + textContainerInset.top - anchorY), max(0, contentSize.height - bounds.height))
        guard abs(contentOffset.y - target) > 1, !isTracking else { return }
        UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            self.contentOffset = CGPoint(x: 0, y: target)
        } completion: { _ in self.coordinator?.save(self) }
    }
}

extension ReaderView: UIViewRepresentable {
    func makeUIView(context: Context) -> ReaderTextView {
        let v = ReaderTextView()
        v.coordinator = context.coordinator
        v.delegate = context.coordinator
        v.anchor = anchor
        handle.focusScenes = { [weak v, weak c = context.coordinator] in v?.focusScenes(c?.band ?? 0...1) }
        handle.paragraph = { [weak v, weak c = context.coordinator] n in
            guard let v, let r = c?.doc?.ranges[n], NSMaxRange(r) <= v.textStorage.length else { return nil }
            return ((v.textStorage.string as NSString).substring(with: r), r)
        }
        handle.nextScene = { [weak c = context.coordinator] n in c?.doc?.order.first { $0 > n } }
        handle.sceneAt = { [weak v] loc in v?.readerLayout.scene(at: loc) }
        handle.lineAtDot = { [weak v] in v?.lineAtDot() }
        handle.selection = { [weak v, weak c = context.coordinator] in
            guard let v, let doc = c?.doc else { return nil }
            return v.readerLayout.selection(v.selectedRange, doc: doc)
        }
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tappedText(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        v.addGestureRecognizer(tap)
        return v
    }

    func updateUIView(_ v: ReaderTextView, context: Context) {
        let c = context.coordinator
        c.events = events
        c.band = band
        c.follow = follow
        let bgColor = PlatformColor(hex: night ? 0x000000 : 0x161616)
        if v.backgroundColor != bgColor {
            v.backgroundColor = bgColor
            #if os(macOS)
            v.enclosingScrollView?.backgroundColor = bgColor
            #endif
        }
        if c.doc == nil || c.size != textSize || c.spacing != lineSpacing || v.anchor != anchor {
            let keep = c.doc == nil ? nil : v.currentPosition()
            let rebuild = c.doc == nil || c.size != textSize || c.spacing != lineSpacing
            v.anchor = anchor
            if rebuild {
                c.size = textSize
                c.spacing = lineSpacing
                c.doc = ReaderDocument(content: content, size: textSize, spacing: lineSpacing)
                v.textStorage.setAttributedString(c.doc!.text)
                c.highlighted = nil
                c.marked = []
                c.spots = []
                c.learnTerms = []
                c.learnRanges = []
            }
            v.setNeedsLayout()
            DispatchQueue.main.async {
                v.layoutIfNeeded()
                if let (n, off) = keep { v.scroll(to: n, offset: off) }
                else if let s = start, !c.restored { v.restore(to: s.sceneN, offset: s.sceneOffset); return }
                c.restored = true
                c.progress(v, force: true)
            }
        }
        if let n = jumpTo {
            DispatchQueue.main.async {
                v.scroll(to: n, offset: 0); jumpTo = nil
                #if DEBUG
                NSLog("HBDBG jump to %d → now at %@ restored=%d", n, String(describing: v.currentPosition()), c.restored ? 1 : 0)
                #endif
                c.save(v); c.progress(v, force: true)
            }
        }
        if c.spots != bookmarks || c.markNight != night {
            c.spots = bookmarks
            DispatchQueue.main.async { c.applyMarks(v.textStorage, v.readerLayout, night: night) }
        }
        if c.learnTerms != learning {
            c.learnTerms = learning
            DispatchQueue.main.async { c.applyLearning(v.textStorage, terms: learning) }
        }
        if c.highlighted != highlight {
            if let old = c.highlighted, NSMaxRange(old) <= v.textStorage.length {
                v.textStorage.removeAttribute(.backgroundColor, range: old)
                c.restoreMarks(v.textStorage, in: old)
            }
            if let new = highlight, NSMaxRange(new) <= v.textStorage.length {
                v.textStorage.addAttribute(.backgroundColor, value: UIColor(hex: night ? 0x4A3A1E : 0x2C4A44), range: new)
                if follow { v.reveal(new, band: band) }
            }
            c.highlighted = highlight
        }
    }
}

extension ReaderView.Coordinator: UIGestureRecognizerDelegate {
    /// A tap on a faintly underlined word (a word the reader is learning) → "Still remember?".
    @objc func tappedText(_ g: UITapGestureRecognizer) {
        guard let v = g.view as? ReaderTextView, v.selectedRange.length == 0 else { return }
        var p = g.location(in: v)
        p.x -= v.textContainerInset.left
        p.y -= v.textContainerInset.top
        let lm = v.readerLayout.layoutManager
        var frac: CGFloat = 0
        let i = lm.characterIndex(for: p, in: v.textContainer, fractionOfDistanceBetweenInsertionPoints: &frac)
        guard i < v.textStorage.length, let term = v.textStorage.attribute(.hbLearning, at: i, effectiveRange: nil) as? String else { return }
        let glyph = lm.glyphIndexForCharacter(at: i)
        guard lm.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: v.textContainer).insetBy(dx: -4, dy: -4).contains(p) else { return }
        events.onLearningTap(term)
    }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

extension ReaderView.Coordinator: UITextViewDelegate {
    func scrollViewWillBeginDragging(_ s: UIScrollView) { events.onScrolling(true) }
    func scrollViewDidEndDragging(_ s: UIScrollView, willDecelerate d: Bool) {
        guard !d, let v = s as? ReaderTextView else { return }
        // slow swipe / finger lifted while still: glide the nearest line onto the reading dot
        v.settleOnLine { [weak self, weak v] in
            guard let self, let v else { return }
            self.save(v); self.progress(v, force: true); self.events.onScrolling(false)
        }
    }
    func scrollViewDidEndDecelerating(_ s: UIScrollView) {
        if let v = s as? ReaderTextView { save(v); progress(v, force: true); events.onScrolling(false) }
    }
    func scrollViewDidScroll(_ s: UIScrollView) {
        if let v = s as? ReaderTextView { progress(v) }
    }
    func scrollViewDidEndScrollingAnimation(_ s: UIScrollView) { if let v = s as? ReaderTextView { save(v) } }   // Listen follows

    /// Line by line: when the finger lifts, the scroll comes to rest with a line exactly on the reading dot.
    func scrollViewWillEndDragging(_ s: UIScrollView, withVelocity v: CGPoint, targetContentOffset t: UnsafeMutablePointer<CGPoint>) {
        guard let tv = s as? ReaderTextView else { return }
        let maxY = max(0, s.contentSize.height - s.bounds.height)
        if t.pointee.y <= 0 || t.pointee.y >= maxY { return }     // let the ends bounce naturally
        if abs(v.y) < 0.2 { t.pointee = s.contentOffset; return } // slow: no fling — settleOnLine glides instead
        t.pointee.y = tv.alignedOffset(t.pointee.y)
    }

    func textView(_ tv: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard let v = tv as? ReaderTextView, let doc, let sel = v.readerLayout.selection(range, doc: doc) else { return nil }
        let actions = SelectionAction.menu(isWord: sel.isWord).map { a in
            UIAction(title: a.title, image: UIImage(systemName: a.icon)) { [weak self, weak v] _ in
                v?.selectedTextRange = nil
                self?.events.onSelection(a, sel)
            }
        }
        return UIMenu(children: actions)
    }

    func progress(_ v: ReaderTextView, force: Bool = false) {
        guard restored, force || Date().timeIntervalSince(lastProgress) > 0.12, let (n, off) = v.currentPosition() else { return }
        lastProgress = Date()
        events.onProgress(n, off)
    }

    func save(_ v: ReaderTextView) {
        guard restored, let (n, off) = v.currentPosition() else { return }
        if let l = lastSaved, l.0 == n, abs(l.1 - off) < 0.02 { return }
        lastSaved = (n, off)
        #if DEBUG
        print("HB position saved: ¶\(n) +\(String(format: "%.2f", off))")
        #endif
        events.onPosition(n, off)
    }
}

// MARK: - macOS
#else
final class ReaderTextView: NSTextView {
    var readerLayout: ReaderLayout!
    weak var coordinator: ReaderView.Coordinator?
    var anchor: CGFloat = 0
    private var menuSelection: ReaderSelection?

    /// A click on a faintly underlined word (a word the reader is learning) → "Still remember?".
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 1, let ts = textStorage {
            let i = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
            for k in [i, i - 1] where k >= 0 && k < ts.length {
                if let term = ts.attribute(.hbLearning, at: k, effectiveRange: nil) as? String {
                    coordinator?.events.onLearningTap(term)
                    return
                }
            }
        }
        super.mouseDown(with: event)
    }

    static func make() -> (NSScrollView, ReaderTextView) {
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        lm.allowsNonContiguousLayout = true
        let tc = NSTextContainer(containerSize: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        tc.widthTracksTextView = true
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)
        let tv = ReaderTextView(frame: .zero, textContainer: tc)
        tv.readerLayout = ReaderLayout(layoutManager: lm, container: tc, storage: storage)
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = true
        tv.backgroundColor = NSColor(hex: 0x161616)
        tv.selectedTextAttributes = [.backgroundColor: NSColor(hex: 0x2C4A44)]
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let sv = NSScrollView()
        sv.drawsBackground = true
        sv.backgroundColor = NSColor(hex: 0x161616)
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.documentView = tv
        sv.contentView.postsBoundsChangedNotifications = true
        return (sv, tv)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let inset = NSSize(width: sideInset(newSize.width), height: 24)
        if textContainerInset != inset { textContainerInset = inset }
    }

    /// Right-click / two-finger click on selected text → our actions only.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let doc = coordinator?.doc, let sel = readerLayout.selection(selectedRange(), doc: doc) else { return nil }
        menuSelection = sel
        let m = NSMenu()
        for (i, a) in SelectionAction.menu(isWord: sel.isWord).enumerated() {
            let item = NSMenuItem(title: a.title, action: #selector(runAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.image = NSImage(systemSymbolName: a.icon, accessibilityDescription: nil)
            m.addItem(item)
        }
        return m
    }

    @objc private func runAction(_ item: NSMenuItem) {
        guard let sel = menuSelection else { return }
        let a = SelectionAction.menu(isWord: sel.isWord)[item.tag]
        setSelectedRange(NSRange(location: sel.range.location, length: 0))
        coordinator?.events.onSelection(a, sel)
    }

    private var clipHeight: CGFloat { enclosingScrollView?.contentView.bounds.height ?? bounds.height }
    var anchorY: CGFloat { anchor > 0 ? anchor * clipHeight : 4 }

    func currentPosition() -> (Int, Double)? {
        guard let doc = coordinator?.doc, let clip = enclosingScrollView?.contentView else { return nil }
        return readerLayout.position(atTopY: clip.bounds.minY + anchorY - textContainerOrigin.y, doc: doc).map { ($0.n, $0.offset) }
    }

    func focusScenes(_ band: ClosedRange<CGFloat>) -> (Int, Int)? {
        guard let doc = coordinator?.doc, let clip = enclosingScrollView?.contentView else { return nil }
        let y0 = clip.bounds.minY + band.lowerBound * clip.bounds.height - textContainerOrigin.y
        let y1 = clip.bounds.minY + band.upperBound * clip.bounds.height - textContainerOrigin.y
        guard let a = readerLayout.position(atTopY: y0, doc: doc)?.n else { return nil }
        return (a, max(a, readerLayout.position(atTopY: y1, doc: doc)?.n ?? a))
    }

    func alignedOffset(_ target: CGFloat) -> CGFloat {
        let maxY = max(0, frame.height - clipHeight)
        guard anchor > 0, let l = readerLayout.line(atY: target + anchorY - textContainerOrigin.y) else {
            return min(max(0, target), maxY)
        }
        return min(max(0, l.textMid + textContainerOrigin.y - anchorY), maxY)
    }

    func lineAtDot() -> (n: Int, range: NSRange, text: String)? {
        guard let clip = enclosingScrollView?.contentView else { return nil }
        return readerLayout.lineInfo(atY: clip.bounds.minY + anchorY - textContainerOrigin.y)
    }

    func scroll(to n: Int, offset: Double) {
        guard let doc = coordinator?.doc, let sv = enclosingScrollView else { return }
        if let r = doc.ranges[n] ?? doc.ranges[doc.order.last { $0 <= n } ?? 0] {
            readerLayout.layoutManager.ensureLayout(forCharacterRange: NSRange(location: 0, length: NSMaxRange(r)))
        }
        guard let y = readerLayout.y(for: n, offset: offset, doc: doc) else { return }
        let target = alignedOffset(y + textContainerOrigin.y - anchorY)
        sv.contentView.scroll(to: NSPoint(x: 0, y: target))
        sv.reflectScrolledClipView(sv.contentView)
    }

    /// After a scroll ends (trackpad / wheel): rest a line on the reading dot.
    func snapToLine() {
        guard let sv = enclosingScrollView else { return }
        let target = alignedOffset(sv.contentView.bounds.minY)
        guard abs(target - sv.contentView.bounds.minY) > 0.5 else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.3
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            sv.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: target))
        }
        sv.reflectScrolledClipView(sv.contentView)
    }

    func reveal(_ r: NSRange, band: ClosedRange<CGFloat>) {
        guard let sv = enclosingScrollView, NSMaxRange(r) <= (string as NSString).length else { return }
        readerLayout.layoutManager.ensureLayout(forCharacterRange: NSRange(location: 0, length: NSMaxRange(r)))
        guard let l = readerLayout.line(atY: readerLayout.rect(of: r).midY) else { return }
        let target = alignedOffset(l.textMid + textContainerOrigin.y - anchorY)
        guard abs(sv.contentView.bounds.minY - target) > 1 else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.35
            sv.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: target))
        }
        sv.reflectScrolledClipView(sv.contentView)
    }
}

extension ReaderView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSScrollView {
        let (sv, tv) = ReaderTextView.make()
        tv.coordinator = context.coordinator
        tv.anchor = anchor
        context.coordinator.observe(sv, tv)
        handle.focusScenes = { [weak tv, weak c = context.coordinator] in tv?.focusScenes(c?.band ?? 0...1) }
        handle.paragraph = { [weak tv, weak c = context.coordinator] n in
            guard let tv, let r = c?.doc?.ranges[n], NSMaxRange(r) <= (tv.string as NSString).length else { return nil }
            return ((tv.string as NSString).substring(with: r), r)
        }
        handle.nextScene = { [weak c = context.coordinator] n in c?.doc?.order.first { $0 > n } }
        handle.sceneAt = { [weak tv] loc in tv?.readerLayout.scene(at: loc) }
        handle.lineAtDot = { [weak tv] in tv?.lineAtDot() }
        handle.selection = { [weak tv, weak c = context.coordinator] in
            guard let tv, let doc = c?.doc else { return nil }
            return tv.readerLayout.selection(tv.selectedRange(), doc: doc)
        }
        NotificationCenter.default.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: sv, queue: .main) { [weak tv] _ in
            MainActor.assumeIsolated { tv?.snapToLine() }
        }
        return sv
    }

    func updateNSView(_ sv: NSScrollView, context: Context) {
        guard let v = sv.documentView as? ReaderTextView else { return }
        let c = context.coordinator
        c.events = events
        c.band = band
        c.follow = follow
        let bgColor = PlatformColor(hex: night ? 0x000000 : 0x161616)
        if v.backgroundColor != bgColor {
            v.backgroundColor = bgColor
            #if os(macOS)
            v.enclosingScrollView?.backgroundColor = bgColor
            #endif
        }
        if c.doc == nil || c.size != textSize || c.spacing != lineSpacing || v.anchor != anchor {
            let keep = c.doc == nil ? nil : v.currentPosition()
            let rebuild = c.doc == nil || c.size != textSize || c.spacing != lineSpacing
            v.anchor = anchor
            if rebuild {
                c.size = textSize
                c.spacing = lineSpacing
                c.doc = ReaderDocument(content: content, size: textSize, spacing: lineSpacing)
                v.textStorage?.setAttributedString(c.doc!.text)
                c.highlighted = nil
                c.marked = []
                c.spots = []
                c.learnTerms = []
                c.learnRanges = []
            }
            DispatchQueue.main.async {
                if let (n, off) = keep { v.scroll(to: n, offset: off) }
                else if let s = start, !c.restored { v.scroll(to: s.sceneN, offset: s.sceneOffset) }
                c.restored = true
                c.progress(v, force: true)
            }
        }
        if let n = jumpTo {
            DispatchQueue.main.async { v.scroll(to: n, offset: 0); jumpTo = nil; c.save(v); c.progress(v, force: true) }
        }
        if let ts = v.textStorage, c.spots != bookmarks || c.markNight != night {
            c.spots = bookmarks
            DispatchQueue.main.async { c.applyMarks(ts, v.readerLayout, night: night) }
        }
        if let ts = v.textStorage, c.learnTerms != learning {
            c.learnTerms = learning
            DispatchQueue.main.async { c.applyLearning(ts, terms: learning) }
        }
        if c.highlighted != highlight, let ts = v.textStorage {
            if let old = c.highlighted, NSMaxRange(old) <= ts.length {
                ts.removeAttribute(.backgroundColor, range: old)
                c.restoreMarks(ts, in: old)
            }
            if let new = highlight, NSMaxRange(new) <= ts.length {
                ts.addAttribute(.backgroundColor, value: NSColor(hex: night ? 0x4A3A1E : 0x2C4A44), range: new)
                if follow { v.reveal(new, band: band) }
            }
            c.highlighted = highlight
        }
    }
}

extension ReaderView.Coordinator {
    func observe(_ sv: NSScrollView, _ tv: ReaderTextView) {
        var pending: DispatchWorkItem?
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: sv.contentView,
                                               queue: .main) { [weak self, weak tv] _ in
            guard let self, let tv else { return }
            self.events.onScrolling(true)
            self.progress(tv)
            pending?.cancel()
            let w = DispatchWorkItem { [weak self, weak tv] in
                if let tv { self?.save(tv); self?.progress(tv, force: true); self?.events.onScrolling(false) }
            }
            pending = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)   // "whenever scrolling stops"
        }
    }

    func progress(_ v: ReaderTextView, force: Bool = false) {
        guard restored, force || Date().timeIntervalSince(lastProgress) > 0.12, let (n, off) = v.currentPosition() else { return }
        lastProgress = Date()
        events.onProgress(n, off)
    }

    func save(_ v: ReaderTextView) {
        guard restored, let (n, off) = v.currentPosition() else { return }
        if let l = lastSaved, l.0 == n, abs(l.1 - off) < 0.02 { return }
        lastSaved = (n, off)
        #if DEBUG
        print("HB position saved: ¶\(n) +\(String(format: "%.2f", off))")
        #endif
        events.onPosition(n, off)
    }
}
#endif
