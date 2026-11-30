import SwiftUI
import WidgetKit

/// Home / lock screen widget (docs/WORDS.md §5): one of the words you're learning + its meaning, changing a few
/// times a day. Tap → the word page in the app. The app writes the list into the shared App Group.
struct WidgetWord: Codable, Hashable {
    let term: String
    let meaning: String?
    let list: String
    let listTitle: String
}

enum WidgetStore {
    static let group = "group.com.ninadkale.hellobook"
    static let key = "hb.widgetWords"
    static func words() -> [WidgetWord] {
        guard let d = UserDefaults(suiteName: group)?.data(forKey: key),
              let w = try? JSONDecoder().decode([WidgetWord].self, from: d) else { return [] }
        return w
    }
}

struct WordEntry: TimelineEntry {
    let date: Date
    let word: WidgetWord?
}

struct WordsProvider: TimelineProvider {
    func placeholder(in context: Context) -> WordEntry {
        WordEntry(date: .now, word: WidgetWord(term: "itinerary", meaning: "A detailed plan or route of a journey.",
                                               list: "travel", listTitle: "Travel"))
    }
    func getSnapshot(in context: Context, completion: @escaping (WordEntry) -> Void) {
        completion(WordEntry(date: .now, word: WidgetStore.words().first ?? placeholder(in: context).word))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<WordEntry>) -> Void) {
        let words = WidgetStore.words().shuffled()
        guard !words.isEmpty else { completion(Timeline(entries: [WordEntry(date: .now, word: nil)], policy: .never)); return }
        let entries = words.prefix(8).enumerated().map { i, w in
            WordEntry(date: Calendar.current.date(byAdding: .hour, value: 3 * i, to: .now) ?? .now, word: w)
        }
        completion(Timeline(entries: entries, policy: .atEnd))
    }
}

struct WordWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: WordEntry
    private let teal = Color(red: 0.50, green: 0.77, blue: 0.72)

    var body: some View {
        Group {
            if let w = entry.word {
                switch family {
                case .accessoryRectangular:
                    VStack(alignment: .leading, spacing: 1) {
                        Text(w.term).font(.headline).lineLimit(1)
                        if let m = w.meaning { Text(m).font(.caption).lineLimit(2) }
                    }
                case .accessoryInline:
                    Text("\(w.term) — \(w.meaning ?? "")")
                default:
                    VStack(alignment: .leading, spacing: 6) {
                        Text(w.listTitle.uppercased()).font(.system(size: 10, weight: .semibold)).kerning(1.2)
                            .foregroundStyle(teal)
                        Text(w.term).font(.system(size: family == .systemSmall ? 22 : 26, weight: .semibold))
                            .foregroundStyle(.white).minimumScaleFactor(0.6).lineLimit(2)
                        if let m = w.meaning {
                            Text(m).font(.system(size: 13)).foregroundStyle(.white.opacity(0.75))
                                .lineLimit(family == .systemSmall ? 3 : 4)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            } else {
                Text("Save words while reading — they’ll appear here.").font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .containerBackground(for: .widget) { Color(red: 0.09, green: 0.09, blue: 0.09) }
        .widgetURL(entry.word.flatMap { w in
            var c = URLComponents(); c.scheme = "hellobook"; c.host = "word"
            c.queryItems = [URLQueryItem(name: "list", value: w.list), URLQueryItem(name: "term", value: w.term)]
            return c.url
        })
    }
}

@main
struct HelloBookWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "HelloBookWords", provider: WordsProvider()) { WordWidgetView(entry: $0) }
            .configurationDisplayName("My words")
            .description("A word you're learning, a few times a day.")
            .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular, .accessoryInline])
    }
}
