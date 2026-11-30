import Foundation
import Supabase
#if os(iOS)
import WidgetKit
#endif

// Words v2 (docs/WORDS.md): lists (My words + bundles), learning progress, the three stages and the feed picker.

struct WordBundle: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String?
    let sort: Int
}

struct BundleEntry: Codable, Identifiable, Hashable {
    let id: UUID
    let bundleId: String
    let kind: String            // word | phrasal | idiom
    let term: String
    let meaning: String
    let sort: Int
    enum CodingKeys: String, CodingKey { case id, kind, term, meaning, sort; case bundleId = "bundle_id" }

    var kindTitle: String { kind == "phrasal" ? "Phrasal verbs" : kind == "idiom" ? "Idioms" : "Words" }
}

/// A list the reader practises on its own: their saved words, or one bundle.
enum WordList: Hashable, Identifiable {
    case mine
    case bundle(WordBundle)
    var key: String { if case .bundle(let b) = self { return b.id }; return "mine" }
    var id: String { key }
    var title: String { if case .bundle(let b) = self { return b.title }; return "My words" }
}

enum Stage: String, Codable { case new, learning, known }

struct WordProgress: Codable, Hashable {
    var list: String
    var word: String                // lower-case term
    var stage: Stage = .new
    var dueAt: Date?
    var rightDays: [String] = []    // local "yyyy-MM-dd"
    var recent: [String] = []       // fill-the-gap sentences already shown
    var lastSeen: Date?
    enum CodingKeys: String, CodingKey {
        case list, word, stage, recent
        case dueAt = "due_at", rightDays = "right_days", lastSeen = "last_seen"
    }
}

/// One thing to learn in a list: a saved word or a bundle entry.
struct LearnItem: Identifiable, Hashable {
    let key: String                 // lower-case term (progress key)
    let term: String                // as shown
    let meaning: String?
    let sentence: String?           // where the reader found it (My words)
    let saved: SavedWord?
    let entry: BundleEntry?
    var id: String { key }
}

/// The three stages, in one place. "Known" = answered right on two different (local) days; a miss → learning.
enum Learning {
    enum Outcome { case right, wrong }

    static func day(_ d: Date, _ cal: Calendar = .current) -> String {
        let c = cal.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// - firstSwipe: a "know it" swipe on a word seen for the first time today doesn't count as a right day yet.
    static func apply(_ p: WordProgress, _ outcome: Outcome, now: Date = Date(), cal: Calendar = .current,
                      firstSwipe: Bool = false) -> WordProgress {
        var p = p
        let today = day(now, cal)
        let seenBeforeToday = p.lastSeen.map { day($0, cal) != today } ?? false
        p.lastSeen = now
        switch outcome {
        case .wrong:
            p.stage = .learning
            p.rightDays = []
            p.dueAt = now.addingTimeInterval(10 * 60)                       // soon
        case .right:
            if firstSwipe && p.stage == .new && !seenBeforeToday {
                p.stage = .learning
                p.dueAt = cal.date(byAdding: .day, value: 1, to: now)       // come back tomorrow
                return p
            }
            if !p.rightDays.contains(today) { p.rightDays.append(today) }
            if p.rightDays.count >= 2 {
                p.stage = .known
                p.dueAt = cal.date(byAdding: .day, value: 30, to: now)      // now and then, so it stays known
            } else {
                p.stage = .learning
                p.dueAt = cal.date(byAdding: .day, value: p.rightDays.count == 1 ? 3 : 1, to: now)
            }
        }
        return p
    }

    /// Next words for the feed. Due learning words first (interleaved with a new word every 3), then due known
    /// words; if nothing is due, learning words that aren't due yet (extra practice). Skips words just shown.
    static func next(_ items: [LearnItem], _ progress: [String: WordProgress], now: Date = Date(),
                     avoid: Set<String> = [], count: Int = 8) -> [LearnItem] {
        let pool = items.filter { !avoid.contains($0.key) }
        func p(_ i: LearnItem) -> WordProgress? { progress[i.key] }
        let due = pool.filter { (p($0)?.stage == .learning) && (p($0)?.dueAt ?? .distantPast) <= now }
            .sorted { (p($0)?.dueAt ?? .distantPast) < (p($1)?.dueAt ?? .distantPast) }
        let fresh = pool.filter { p($0) == nil || p($0)?.stage == .new }
        let knownDue = pool.filter { p($0)?.stage == .known && (p($0)?.dueAt ?? .distantFuture) <= now }
        var out: [LearnItem] = []
        var d = due[...], f = fresh[...]
        while out.count < count && (!d.isEmpty || !f.isEmpty) {
            for _ in 0..<3 where !d.isEmpty && out.count < count { out.append(d.removeFirst()) }
            if !f.isEmpty && out.count < count { out.append(f.removeFirst()) }
        }
        for k in knownDue where out.count < count { out.append(k) }
        if out.isEmpty {
            let later = pool.filter { p($0)?.stage == .learning }
                .sorted { (p($0)?.dueAt ?? .distantPast) < (p($1)?.dueAt ?? .distantPast) }
            out = Array(later.prefix(count))
        }
        return out
    }

    static func counts(_ items: [LearnItem], _ progress: [String: WordProgress]) -> (new: Int, learning: Int, known: Int) {
        var n = 0, l = 0, k = 0
        for i in items {
            switch progress[i.key]?.stage ?? .new { case .new: n += 1; case .learning: l += 1; case .known: k += 1 }
        }
        return (n, l, k)
    }
}

/// Bundles, their entries and the reader's progress (all lists). Owned by AppModel.
@MainActor
final class WordsStore: ObservableObject {
    @Published private(set) var bundles: [WordBundle] = []
    @Published private(set) var entries: [String: [BundleEntry]] = [:]          // bundle id → entries
    @Published private(set) var progress: [String: [String: WordProgress]] = [:] // list → word → progress

    private let client: () -> SupabaseClient
    var savedWords: () -> [SavedWord] = { [] }
    init(client: @escaping () -> SupabaseClient) { self.client = client }

    /// The widget's list (home / lock screen): words being learned (any list), else the reader's saved words.
    func publishWidget() {
        #if os(iOS)
        struct W: Codable { let term: String; let meaning: String?; let list: String; let listTitle: String }
        var out: [W] = []
        let saved = savedWords()
        for (list, words) in progress {
            for (w, p) in words where p.stage == .learning {
                if list == "mine", let s = saved.first(where: { $0.word.lowercased() == w }) {
                    out.append(W(term: s.card.word, meaning: s.card.meaning, list: "mine", listTitle: "My words"))
                } else if let e = entries[list]?.first(where: { $0.term.lowercased() == w }) {
                    out.append(W(term: e.term, meaning: e.meaning, list: list,
                                 listTitle: bundles.first { $0.id == list }?.title ?? "Words"))
                }
            }
        }
        if out.isEmpty {
            out = saved.prefix(20).map { W(term: $0.card.word, meaning: $0.card.meaning, list: "mine", listTitle: "My words") }
        }
        guard let d = try? JSONEncoder().encode(Array(out.shuffled().prefix(30))),
              let defaults = UserDefaults(suiteName: "group.com.ninadkale.hellobook") else { return }
        defaults.set(d, forKey: "hb.widgetWords")
        WidgetCenter.shared.reloadTimelines(ofKind: "HelloBookWords")
        #endif
    }

    /// Bundles and all their entries (≈ 900 small rows — one request, so every bundle can show its counts).
    func loadBundles() async {
        if let b: [WordBundle] = try? await client().from("bundles").select("id,title,subtitle,sort").order("sort")
            .execute().value { bundles = b }
        if let e: [BundleEntry] = try? await client().from("bundle_entries")
            .select("id,bundle_id,kind,term,meaning,sort").order("bundle_id").order("sort").range(from: 0, to: 1999)
            .execute().value { entries = Dictionary(grouping: e, by: \.bundleId) }
    }

    func loadEntries(_ bundle: String) async {
        guard entries[bundle] == nil else { return }
        if let e: [BundleEntry] = try? await client().from("bundle_entries")
            .select("id,bundle_id,kind,term,meaning,sort").eq("bundle_id", value: bundle).order("sort")
            .execute().value { entries[bundle] = e }
    }

    func loadProgress() async {
        var all: [WordProgress] = []
        var from = 0
        while true {
            guard let rows: [WordProgress] = try? await client().from("word_progress")
                .select("list,word,stage,due_at,right_days,recent,last_seen").range(from: from, to: from + 999)
                .execute().value else { break }
            all += rows
            if rows.count < 1000 { break }
            from += 1000
        }
        var map: [String: [String: WordProgress]] = [:]
        for p in all { map[p.list, default: [:]][p.word] = p }
        progress = map
        publishWidget()
    }

    func items(_ list: WordList, saved: [SavedWord]) -> [LearnItem] {
        switch list {
        case .mine:
            return saved.map { LearnItem(key: $0.word.lowercased(), term: $0.card.word, meaning: $0.card.meaning,
                                         sentence: $0.sentence, saved: $0, entry: nil) }
        case .bundle(let b):
            return (entries[b.id] ?? []).map { LearnItem(key: $0.term.lowercased(), term: $0.term, meaning: $0.meaning,
                                                         sentence: nil, saved: nil, entry: $0) }
        }
    }

    func progress(_ list: WordList) -> [String: WordProgress] { progress[list.key] ?? [:] }

    /// Record an answer (swipe or quiz) and save it.
    func record(_ list: WordList, _ item: LearnItem, _ outcome: Learning.Outcome, firstSwipe: Bool = false) {
        let old = progress[list.key]?[item.key] ?? WordProgress(list: list.key, word: item.key)
        save(Learning.apply(old, outcome, firstSwipe: firstSwipe))
    }

    /// A word the reader used well with Vincent (counts as answered right today).
    func usedWell(list key: String, word: String) {
        let k = word.lowercased()
        let old = progress[key]?[k] ?? WordProgress(list: key, word: k)
        save(Learning.apply(old, .right))
    }

    func remember(_ list: WordList, _ item: LearnItem, sentence: String) {
        var p = progress[list.key]?[item.key] ?? WordProgress(list: list.key, word: item.key)
        p.recent = Array((p.recent + [sentence]).suffix(6))
        save(p)
    }

    private func save(_ p: WordProgress) {
        progress[p.list, default: [:]][p.word] = p
        Task { _ = try? await client().from("word_progress").upsert(p).execute() }
        publishWidget()
    }

    /// Words to underline while reading: saved words (unless known) + bundle words the reader has started.
    func readingTerms(saved: [SavedWord]) -> Set<String> {
        var s = Set<String>()
        let mine = progress["mine"] ?? [:]
        for w in saved where mine[w.word.lowercased()]?.stage != .known { s.insert(w.word.lowercased()) }
        for (list, words) in progress where list != "mine" { for (w, p) in words where p.stage == .learning { s.insert(w) } }
        return s
    }

    /// Where a tapped word comes from: (list key, the bundle entry if it is a bundle word).
    func source(of term: String, saved: [SavedWord]) -> (list: String, saved: SavedWord?, entry: BundleEntry?)? {
        if let w = saved.first(where: { $0.word.lowercased() == term }) { return ("mine", w, nil) }
        for (list, words) in progress where list != "mine" && words[term] != nil {
            if let e = entries[list]?.first(where: { $0.term.lowercased() == term }) { return (list, nil, e) }
        }
        return nil
    }

    /// "Still remember?" while reading: remembered → right, forgot → back to learning.
    func recalled(list key: String, word: String, _ remembered: Bool) {
        let k = word.lowercased()
        let old = progress[key]?[k] ?? WordProgress(list: key, word: k)
        save(Learning.apply(old, remembered ? .right : .wrong))
    }

    /// Terms the reader is learning (any list) — for the faint underline while reading.
    var learningTerms: Set<String> {
        var s = Set<String>()
        for (_, words) in progress { for (w, p) in words where p.stage != .known { s.insert(w) } }
        return s
    }
}
