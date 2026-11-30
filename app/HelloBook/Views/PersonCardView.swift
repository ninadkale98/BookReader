import SwiftUI

/// Meaning on a character's name → who they are so far (from People: spoiler-free, up to the reader's place).
struct PersonCardView: View {
    let selected: String
    let people: [StorySoFar.Person]
    let askAI: (StorySoFar.Person) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("WHO IS THIS?").font(Theme.ui(11, .medium)).kerning(1.3).foregroundStyle(Theme.accent)
                    .padding(.top, 26)
                ForEach(people, id: \.self) { p in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(p.name).font(Theme.ui(28, .medium)).foregroundStyle(Theme.text)
                        Text(p.who).font(Theme.ui(17)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                        Button { askAI(p) } label: {
                            Label("Ask AI about \(p.name)", systemImage: "sparkles")
                        }
                        .buttonStyle(PillButton(filled: false))
                        .padding(.top, 2)
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
                }
                Text("Only what you've read so far — no spoilers.").font(Theme.ui(13)).foregroundStyle(Theme.dim)
            }
            .padding(.horizontal, 22).padding(.bottom, 24)
            .frame(maxWidth: 640, alignment: .leading).frame(maxWidth: .infinity)
        }
        .background(Theme.sheet)
        .nightReading()
    }

    /// People whose name matches the selected text ("Darcy" → Mr. Darcy; "Bennet" → every Bennet).
    static func matches(_ selected: String, in people: [StorySoFar.Person]) -> [StorySoFar.Person] {
        let titles: Set<String> = ["mr", "mrs", "miss", "ms", "dr", "sir", "lady", "lord", "the"]
        func tokens(_ s: String) -> [String] {
            s.lowercased().replacingOccurrences(of: "’s", with: "").replacingOccurrences(of: "'s", with: "")
                .split { !$0.isLetter }.map(String.init).filter { !titles.contains($0) }
        }
        let want = tokens(selected)
        guard !want.isEmpty else { return [] }
        return people.filter { p in
            let have = tokens(p.name)
            return want.allSatisfy { have.contains($0) }
        }
    }
}
