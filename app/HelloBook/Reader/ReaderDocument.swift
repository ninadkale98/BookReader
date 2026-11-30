import Foundation
#if os(iOS)
import UIKit
#else
import AppKit
#endif

extension NSAttributedString.Key {
    /// Paragraph number (`Scene.n`) of every character — maps a tap or the top of the screen back to the book.
    static let hbScene = NSAttributedString.Key("hb.scene")
    static let hbLearning = NSAttributedString.Key("hb.learning")     // a word the reader is learning (its term)
}

/// The whole book as one attributed string (one continuous flow, artifact 002 screen 5).
struct ReaderDocument {
    let text: NSAttributedString
    /// character range of each paragraph, by `n`
    let ranges: [Int: NSRange]
    let order: [Int]
    let headingRanges: [NSRange]            // titles / headings / bylines (no learning underline there)

    init(content: BookContent, size: CGFloat, spacing: CGFloat = Theme.lineHeight) {
        let out = NSMutableAttributedString()
        var ranges: [Int: NSRange] = [:]
        var order: [Int] = []
        var headings: [NSRange] = []
        let body = Theme.readingFont(size)
        let ink = PlatformColor(hex: 0xE4E1DC)
        let secondary = PlatformColor(hex: 0xA8A49E)
        let dim = PlatformColor(hex: 0x85817B)

        func style(_ lineHeight: CGFloat, after: CGFloat, before: CGFloat = 0, align: NSTextAlignment = .natural,
                   indent: CGFloat = 0) -> NSParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.minimumLineHeight = lineHeight
            p.maximumLineHeight = lineHeight
            p.paragraphSpacing = after
            p.paragraphSpacingBefore = before
            p.alignment = align
            p.headIndent = indent
            p.firstLineHeadIndent = indent
            p.lineBreakMode = .byWordWrapping
            #if os(iOS)
            p.hyphenationFactor = 0.2
            #endif
            return p
        }
        let normal = style(size * spacing, after: size * 0.75)

        for (i, sc) in content.scenes.enumerated() {
            var attrs: [NSAttributedString.Key: Any] = [.font: body, .foregroundColor: ink, .paragraphStyle: normal,
                                                         .hbScene: sc.n]
            var s: String
            switch sc.kind {
            case "heading":
                s = (sc.text ?? "").uppercased()
                let f = Theme.readingFont(max(12, size * 0.62), weight: 500)
                attrs[.font] = f
                attrs[.foregroundColor] = secondary
                attrs[.kern] = 1.6
                if (sc.level ?? 1) <= 1 {
                    // a chapter: centred, a light dotted underline, and more air before it so chapters feel separate
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue
                    attrs[.underlineColor] = dim.withAlphaComponent(0.7)
                    attrs[.paragraphStyle] = style(f.pointSize * 1.8, after: size * 1.4, before: i == 0 ? 0 : size * 3.2,
                                                   align: .center)
                } else {
                    attrs[.paragraphStyle] = style(f.pointSize * 1.5, after: size * 1.0, before: i == 0 ? 0 : size * 1.6)
                }
            case "title":
                s = sc.text ?? ""
                let f = Theme.readingFont(size * 1.4, weight: 500)
                attrs[.font] = f
                attrs[.paragraphStyle] = style(f.pointSize * 1.3, after: size, align: .center)
            case "byline", "front_matter":
                s = sc.text ?? ""
                attrs[.foregroundColor] = secondary
                attrs[.font] = Theme.readingFont(size * 0.85)
                attrs[.paragraphStyle] = style(size * 0.85 * 1.5, after: size * 0.75, align: .center)
            case "figure", "table":
                s = "▢  " + (sc.caption ?? (sc.kind == "figure" ? "Picture" : "Table"))
                attrs[.foregroundColor] = dim
                attrs[.font] = Theme.readingFont(size * 0.8)
                attrs[.paragraphStyle] = style(size * 0.8 * 1.5, after: size * 0.9)
            case "equation":
                s = sc.latex ?? sc.text ?? ""
                attrs[.foregroundColor] = secondary
                attrs[.paragraphStyle] = style(size * spacing, after: size * 0.75, align: .center)
            case "list_item":
                s = "•  " + (sc.text ?? "")
                attrs[.paragraphStyle] = style(size * spacing, after: size * 0.4, indent: size * 0.6)
            case "quote":
                s = sc.text ?? ""
                attrs[.paragraphStyle] = style(size * spacing, after: size * 0.75, indent: size * 1.2)
            case "reference", "caption":
                s = sc.text ?? ""
                attrs[.font] = Theme.readingFont(size * 0.8)
                attrs[.foregroundColor] = secondary
                attrs[.paragraphStyle] = style(size * 0.8 * 1.5, after: size * 0.5)
            default:
                s = sc.text ?? ""
            }
            s = s.replacingOccurrences(of: "$", with: "")      // inline LaTeX markers (math rendering: later)
            if s.isEmpty { continue }
            let start = out.length
            let piece = NSMutableAttributedString(string: s + "\n", attributes: attrs)
            if attrs[.underlineStyle] != nil, !s.isEmpty {        // the dotted underline ends at the last letter
                piece.removeAttribute(.kern, range: NSRange(location: (s as NSString).length - 1, length: 1))
                piece.removeAttribute(.underlineStyle, range: NSRange(location: (s as NSString).length, length: 1))
            }
            out.append(piece)
            ranges[sc.n] = NSRange(location: start, length: (s as NSString).length)
            order.append(sc.n)
            if ["heading", "title", "byline", "front_matter"].contains(sc.kind) { headings.append(ranges[sc.n]!) }
        }
        text = out
        self.ranges = ranges
        self.order = order
        self.headingRanges = headings
    }
}

/// Layout helpers shared by the iOS and macOS text views (TextKit 1: precise rects for exact positions).
struct ReaderLayout {
    let layoutManager: NSLayoutManager
    let container: NSTextContainer
    let storage: NSTextStorage

    /// Character under a point (in text-container coordinates), only if the point is really on a glyph.
    func characterIndex(at p: CGPoint) -> Int? {
        guard storage.length > 0 else { return nil }
        let idx = layoutManager.characterIndex(for: p, in: container, fractionOfDistanceBetweenInsertionPoints: nil)
        guard idx < storage.length else { return nil }
        let g = layoutManager.glyphIndexForCharacter(at: idx)
        let r = layoutManager.boundingRect(forGlyphRange: NSRange(location: g, length: 1), in: container)
        return r.insetBy(dx: -6, dy: -6).contains(p) ? idx : nil
    }

    /// The word around a character: letters, digits, apostrophes and inner hyphens.
    func wordRange(at idx: Int) -> NSRange? {
        let s = storage.string as NSString
        func isWord(_ i: Int) -> Bool {
            guard i >= 0, i < s.length, let u = UnicodeScalar(s.character(at: i)) else { return false }
            return CharacterSet.letters.contains(u) || CharacterSet.decimalDigits.contains(u) || "'’-".unicodeScalars.contains(u)
        }
        guard isWord(idx) else { return nil }
        var a = idx, b = idx
        while isWord(a - 1) { a -= 1 }
        while isWord(b + 1) { b += 1 }
        var r = NSRange(location: a, length: b - a + 1)
        while r.length > 0, "'’-".contains(s.substring(with: NSRange(location: r.location, length: 1))) { r.location += 1; r.length -= 1 }
        while r.length > 0, "'’-".contains(s.substring(with: NSRange(location: r.location + r.length - 1, length: 1))) { r.length -= 1 }
        return r.length > 0 ? r : nil
    }

    /// The sentence around a character, for the line attached to a question.
    func sentence(at idx: Int, in paragraph: NSRange) -> String {
        let s = storage.string as NSString
        let para = s.substring(with: paragraph)
        let local = max(0, min(idx - paragraph.location, (para as NSString).length - 1))
        var found = para
        para.enumerateSubstrings(in: para.startIndex..., options: .bySentences) { sub, r, _, stop in
            if NSRange(r, in: para).contains(local) || NSRange(r, in: para).location > local {
                found = sub ?? para; stop = true
            }
        }
        return found.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func scene(at idx: Int) -> Int? {
        guard idx >= 0, idx < storage.length else { return nil }
        return storage.attribute(.hbScene, at: idx, effectiveRange: nil) as? Int
    }

    func rect(of range: NSRange) -> CGRect {
        let g = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        return layoutManager.boundingRect(forGlyphRange: g, in: container)
    }

    /// Reading position of the line at the top of the screen: paragraph + fraction of its height.
    func position(atTopY y: CGFloat, doc: ReaderDocument) -> (n: Int, offset: Double)? {
        guard let idx = characterIndex(at: CGPoint(x: 2, y: max(0, y))) ?? nearestCharacter(y: y),
              let n = scene(at: idx), let r = doc.ranges[n] else { return nil }
        let rect = self.rect(of: r)
        let off = rect.height > 0 ? Double((y - rect.minY) / rect.height) : 0
        return (n, min(max(off, 0), 1))
    }

    private func nearestCharacter(y: CGFloat) -> Int? {
        let idx = layoutManager.characterIndex(for: CGPoint(x: 2, y: max(0, y)), in: container,
                                               fractionOfDistanceBetweenInsertionPoints: nil)
        return idx < storage.length ? idx : nil
    }

    /// y (container coordinates) for a saved reading position.
    func y(for n: Int, offset: Double, doc: ReaderDocument) -> CGFloat? {
        let key = doc.ranges[n] != nil ? n : (doc.order.last { $0 <= n } ?? doc.order.first)
        guard let k = key, let r = doc.ranges[k] else { return nil }
        let rect = self.rect(of: r)
        return rect.minY + CGFloat(offset) * rect.height
    }
}
