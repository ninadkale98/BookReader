import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// What the reading surface tells the screen (gestures from artifact 002, screen 5).
struct ReaderEvents {
    var onWordTap: (_ word: String, _ rect: CGRect, _ scene: Int, _ range: NSRange) -> Void = { _, _, _, _ in }
    var onDoubleTap: () -> Void = {}
    var onHold: (_ scene: Int, _ sentence: String) -> Void = { _, _ in }
    var onHoldEnd: () -> Void = {}
    var onPosition: (_ n: Int, _ offset: Double) -> Void = { _, _ in }
    var onScroll: () -> Void = {}
}

/// Continuous, non-editable book text. Scroll = read on; single tap on a word; double-tap; hold 0.5 s.
struct ReaderView {
    let content: BookContent
    let textSize: CGFloat
    let start: ReadingPosition?
    @Binding var jumpTo: Int?
    var highlight: NSRange?
    var events: ReaderEvents

    final class Coordinator: NSObject {
        var doc: ReaderDocument?
        var size: CGFloat = 0
        var events = ReaderEvents()
        var restored = false
        var lastSaved: (Int, Double)?
        var highlighted: NSRange?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
}

private func topInset(_ size: CGSize) -> CGFloat { 24 }
private func sideInset(_ width: CGFloat) -> CGFloat { max(Theme.sideMargin, (width - Theme.maxColumn) / 2) }

// MARK: - iOS / iPadOS
#if os(iOS)
final class ReaderTextView: UITextView, UIGestureRecognizerDelegate {
    let readerLayout: ReaderLayout
    weak var coordinator: ReaderView.Coordinator?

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
        isSelectable = false
        backgroundColor = UIColor(hex: 0x161616)
        showsVerticalScrollIndicator = false
        alwaysBounceVertical = true
        contentInsetAdjustmentBehavior = .automatic

        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
        double.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: self, action: #selector(singleTap(_:)))
        single.require(toFail: double)                     // waits ~250 ms to rule out a double-tap
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(hold(_:)))
        hold.minimumPressDuration = 0.5
        hold.allowableMovement = 10
        [double, single, hold].forEach { $0.delegate = self; addGestureRecognizer($0) }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        let inset = UIEdgeInsets(top: topInset(bounds.size), left: sideInset(bounds.width), bottom: 120, right: sideInset(bounds.width))
        if textContainerInset != inset { textContainerInset = inset }
        super.layoutSubviews()
        if pendingScroll != nil { DispatchQueue.main.async { [weak self] in self?.runPendingScroll() } }
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool { true }

    private func containerPoint(_ g: UIGestureRecognizer) -> CGPoint {
        let p = g.location(in: self)
        return CGPoint(x: p.x - textContainerInset.left, y: p.y - textContainerInset.top)
    }

    @objc private func singleTap(_ g: UITapGestureRecognizer) {
        guard let c = coordinator, let idx = readerLayout.characterIndex(at: containerPoint(g)),
              let r = readerLayout.wordRange(at: idx), let n = readerLayout.scene(at: idx) else { return }
        var rect = readerLayout.rect(of: r)
        rect.origin.x += textContainerInset.left - contentOffset.x
        rect.origin.y += textContainerInset.top - contentOffset.y
        c.events.onWordTap((textStorage.string as NSString).substring(with: r), rect, n, r)
    }

    @objc private func doubleTap(_ g: UITapGestureRecognizer) { coordinator?.events.onDoubleTap() }

    @objc private func hold(_ g: UILongPressGestureRecognizer) {
        if [.ended, .cancelled, .failed].contains(g.state) { coordinator?.events.onHoldEnd(); return }
        guard g.state == .began, let c = coordinator, let doc = c.doc else { return }
        let p = containerPoint(g)
        let idx = readerLayout.characterIndex(at: p)
            ?? readerLayout.layoutManager.characterIndex(for: p, in: textContainer, fractionOfDistanceBetweenInsertionPoints: nil)
        guard let n = readerLayout.scene(at: min(idx, max(0, textStorage.length - 1))), let pr = doc.ranges[n] else { return }
        Haptics.tick()
        c.events.onHold(n, readerLayout.sentence(at: idx, in: pr))
    }

    var topY: CGFloat { contentOffset.y + adjustedContentInset.top }

    func currentPosition() -> (Int, Double)? {
        guard let doc = coordinator?.doc else { return nil }
        return readerLayout.position(atTopY: topY - textContainerInset.top + 4, doc: doc).map { ($0.n, $0.offset) }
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
        alpha = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self else { return }
            self.scroll(to: n, offset: offset)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                if let (cur, _) = self.currentPosition(), cur != n { self.scroll(to: n, offset: offset) }
                UIView.animate(withDuration: 0.2) { self.alpha = 1 }
                self.coordinator?.restored = true
            }
        }
    }

    func scroll(to n: Int, offset: Double) {
        guard let doc = coordinator?.doc else { return }
        guard window != nil, bounds.height > 0 else { pendingScroll = (n, offset); return }
        // Lay out everything up to the target first: with lazy layout the book's height is only estimated.
        if let r = doc.ranges[n] ?? doc.ranges[doc.order.last { $0 <= n } ?? 0] {
            readerLayout.layoutManager.ensureLayout(forCharacterRange: NSRange(location: 0, length: NSMaxRange(r)))
        }
        layoutIfNeeded()
        guard let y = readerLayout.y(for: n, offset: offset, doc: doc) else { return }
        let target = y + textContainerInset.top - adjustedContentInset.top - 4
        let maxY = max(0, contentSize.height - bounds.height + adjustedContentInset.bottom)
        // Note: UITextView ignores `contentOffset =` for far jumps here; moving the bounds origin works.
        var b = bounds
        b.origin.y = min(max(-adjustedContentInset.top, target), maxY)
        bounds = b
    }
}

extension ReaderView: UIViewRepresentable {
    func makeUIView(context: Context) -> ReaderTextView {
        let v = ReaderTextView()
        v.coordinator = context.coordinator
        v.delegate = context.coordinator
        return v
    }

    func updateUIView(_ v: ReaderTextView, context: Context) {
        let c = context.coordinator
        c.events = events
        if c.doc == nil || c.size != textSize {
            let keep = c.doc == nil ? nil : v.currentPosition()
            c.size = textSize
            c.doc = ReaderDocument(content: content, size: textSize)
            v.textStorage.setAttributedString(c.doc!.text)
            DispatchQueue.main.async {
                if let (n, off) = keep { v.scroll(to: n, offset: off) }
                else if let s = start, !c.restored { v.restore(to: s.sceneN, offset: s.sceneOffset); return }
                c.restored = true
            }
        }
        if let n = jumpTo {
            DispatchQueue.main.async { v.scroll(to: n, offset: 0); jumpTo = nil; c.save(v) }
        }
        if c.highlighted != highlight {
            if let old = c.highlighted, NSMaxRange(old) <= v.textStorage.length {
                v.textStorage.removeAttribute(.backgroundColor, range: old)
            }
            if let new = highlight, NSMaxRange(new) <= v.textStorage.length {
                v.textStorage.addAttribute(.backgroundColor, value: UIColor(hex: 0x22332F), range: new)
            }
            c.highlighted = highlight
        }
    }
}

extension ReaderView.Coordinator: UITextViewDelegate {
    func scrollViewWillBeginDragging(_ s: UIScrollView) { events.onScroll() }
    func scrollViewDidEndDragging(_ s: UIScrollView, willDecelerate d: Bool) { if !d, let v = s as? ReaderTextView { save(v) } }
    func scrollViewDidEndDecelerating(_ s: UIScrollView) { if let v = s as? ReaderTextView { save(v) } }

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
final class ReaderTextView: NSTextView, NSGestureRecognizerDelegate {
    var readerLayout: ReaderLayout!
    weak var coordinator: ReaderView.Coordinator?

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
        tv.isSelectable = false
        tv.drawsBackground = true
        tv.backgroundColor = NSColor(hex: 0x161616)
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
        tv.installGestures()
        return (sv, tv)
    }

    private func installGestures() {
        let double = NSClickGestureRecognizer(target: self, action: #selector(doubleClick(_:)))
        double.numberOfClicksRequired = 2
        let single = NSClickGestureRecognizer(target: self, action: #selector(singleClick(_:)))
        single.numberOfClicksRequired = 1
        let hold = NSPressGestureRecognizer(target: self, action: #selector(hold(_:)))
        hold.minimumPressDuration = 0.5
        hold.allowableMovement = 10
        [double, single, hold].forEach { $0.delegate = self; addGestureRecognizer($0) }
    }

    func gestureRecognizer(_ g: NSGestureRecognizer, shouldRequireFailureOf other: NSGestureRecognizer) -> Bool {
        (g as? NSClickGestureRecognizer)?.numberOfClicksRequired == 1
            && (other as? NSClickGestureRecognizer)?.numberOfClicksRequired == 2
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let inset = NSSize(width: sideInset(newSize.width), height: 24)
        if textContainerInset != inset { textContainerInset = inset }
    }

    private func containerPoint(_ g: NSGestureRecognizer) -> CGPoint {
        let p = g.location(in: self)
        return CGPoint(x: p.x - textContainerOrigin.x, y: p.y - textContainerOrigin.y)
    }

    @objc private func singleClick(_ g: NSClickGestureRecognizer) {
        guard let c = coordinator, let idx = readerLayout.characterIndex(at: containerPoint(g)),
              let r = readerLayout.wordRange(at: idx), let n = readerLayout.scene(at: idx),
              let clip = enclosingScrollView?.contentView else { return }
        var rect = readerLayout.rect(of: r)
        rect.origin.x += textContainerOrigin.x
        rect.origin.y += textContainerOrigin.y - clip.bounds.minY
        c.events.onWordTap((string as NSString).substring(with: r), rect, n, r)
    }

    @objc private func doubleClick(_ g: NSClickGestureRecognizer) { coordinator?.events.onDoubleTap() }

    @objc private func hold(_ g: NSPressGestureRecognizer) {
        if [.ended, .cancelled, .failed].contains(g.state) { coordinator?.events.onHoldEnd(); return }
        guard g.state == .began, let c = coordinator, let doc = c.doc else { return }
        let p = containerPoint(g)
        let idx = readerLayout.characterIndex(at: p)
            ?? readerLayout.layoutManager.characterIndex(for: p, in: textContainer!, fractionOfDistanceBetweenInsertionPoints: nil)
        guard let n = readerLayout.scene(at: min(idx, max(0, (string as NSString).length - 1))), let pr = doc.ranges[n] else { return }
        Haptics.tick()
        c.events.onHold(n, readerLayout.sentence(at: idx, in: pr))
    }

    func currentPosition() -> (Int, Double)? {
        guard let doc = coordinator?.doc, let clip = enclosingScrollView?.contentView else { return nil }
        return readerLayout.position(atTopY: clip.bounds.minY - textContainerOrigin.y + 4, doc: doc).map { ($0.n, $0.offset) }
    }

    func scroll(to n: Int, offset: Double) {
        guard let doc = coordinator?.doc, let sv = enclosingScrollView else { return }
        if let r = doc.ranges[n] ?? doc.ranges[doc.order.last { $0 <= n } ?? 0] {
            readerLayout.layoutManager.ensureLayout(forCharacterRange: NSRange(location: 0, length: NSMaxRange(r)))
        }
        guard let y = readerLayout.y(for: n, offset: offset, doc: doc) else { return }
        let target = max(0, y + textContainerOrigin.y - 4)
        sv.contentView.scroll(to: NSPoint(x: 0, y: target))
        sv.reflectScrolledClipView(sv.contentView)
    }
}

extension ReaderView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSScrollView {
        let (sv, tv) = ReaderTextView.make()
        tv.coordinator = context.coordinator
        context.coordinator.observe(sv, tv)
        return sv
    }

    func updateNSView(_ sv: NSScrollView, context: Context) {
        guard let v = sv.documentView as? ReaderTextView else { return }
        let c = context.coordinator
        c.events = events
        if c.doc == nil || c.size != textSize {
            let keep = c.doc == nil ? nil : v.currentPosition()
            c.size = textSize
            c.doc = ReaderDocument(content: content, size: textSize)
            v.textStorage?.setAttributedString(c.doc!.text)
            DispatchQueue.main.async {
                if let (n, off) = keep { v.scroll(to: n, offset: off) }
                else if let s = start, !c.restored { v.scroll(to: s.sceneN, offset: s.sceneOffset) }
                c.restored = true
            }
        }
        if let n = jumpTo {
            DispatchQueue.main.async { v.scroll(to: n, offset: 0); jumpTo = nil; c.save(v) }
        }
        if c.highlighted != highlight, let ts = v.textStorage {
            if let old = c.highlighted, NSMaxRange(old) <= ts.length { ts.removeAttribute(.backgroundColor, range: old) }
            if let new = highlight, NSMaxRange(new) <= ts.length {
                ts.addAttribute(.backgroundColor, value: NSColor(hex: 0x22332F), range: new)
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
            self.events.onScroll()
            pending?.cancel()
            let w = DispatchWorkItem { [weak self, weak tv] in if let tv { self?.save(tv) } }
            pending = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)   // "whenever scrolling stops"
        }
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
