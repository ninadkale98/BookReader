import SwiftUI

/// Aa — reading settings (synced): text size, line spacing, focus area, side buttons, my language.
struct SettingsSheet: View {
    @EnvironmentObject var model: AppModel
    let book: Book
    let content: BookContent?
    let position: ReadingPosition?
    @State private var pickLanguage = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(book.displayTitle).font(Theme.ui(20, .medium)).foregroundStyle(Theme.text)
                        HStack {
                            Text("\(Int((progress * 100).rounded()))% read")
                            if let label = chapterLabel { Text("·"); Text(label) }
                        }.font(Theme.ui(14)).foregroundStyle(Theme.secondary)
                    }

                    card {
                        HStack { Text("Text size"); Spacer(); Text("\(Int(model.textSize))").monospacedDigit().foregroundStyle(Theme.secondary) }
                        HStack(spacing: 12) {
                            Text("A").font(Theme.ui(14))
                            Slider(value: $model.textSize, in: Double(Theme.readingRange.lowerBound)...Double(Theme.readingRange.upperBound), step: 1) { editing in
                                if !editing { model.saveSettings() }
                            }
                            .tint(Theme.accent)
                            Text("A").font(Theme.ui(22))
                        }.foregroundStyle(Theme.secondary)
                        Divider().overlay(Theme.input)
                        Text("Line spacing")
                        Picker("Line spacing", selection: binding(\.lineSpacing)) {
                            Text("Tight").tag(1.4); Text("Normal").tag(1.6); Text("Relaxed").tag(1.9)
                        }
                        .pickerStyle(.segmented)
                    }

                    card {
                        Toggle("Focus area", isOn: binding(\.focusOn)).tint(Theme.accent)
                        Text("A soft band where you read. The AI knows this is the part you are reading.")
                            .font(Theme.ui(13)).foregroundStyle(Theme.dim)
                        if model.focusOn {
                            Divider().overlay(Theme.input)
                            HStack { Text("Position"); Spacer() }
                            HStack(spacing: 12) {
                                Text("Higher").font(Theme.ui(13)).foregroundStyle(Theme.dim)
                                Slider(value: $model.focusShift, in: -0.2...0.2) { editing in
                                    if !editing { model.saveSettings() }
                                }
                                .tint(Theme.accent)
                                Text("Lower").font(Theme.ui(13)).foregroundStyle(Theme.dim)
                            }
                            Text("Size")
                            Picker("Size", selection: binding(\.focusSize)) {
                                Text("Small").tag(0); Text("Medium").tag(1); Text("Large").tag(2)
                            }
                            .pickerStyle(.segmented)
                        }
                    }

                    card {
                        Text("Side buttons")
                        Picker("Side buttons", selection: binding(\.railLeft)) {
                            Text("Left").tag(true); Text("Right").tag(false)
                        }
                        .pickerStyle(.segmented)
                        Divider().overlay(Theme.input)
                        Button { pickLanguage = true } label: {
                            HStack {
                                Text("My language").foregroundStyle(Theme.text)
                                Spacer()
                                Text(model.myLanguage ?? "Not set").foregroundStyle(Theme.secondary)
                                Image(systemName: "chevron.right").font(.system(size: 13)).foregroundStyle(Theme.dim)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .font(Theme.ui(15)).foregroundStyle(Theme.text)
                .padding(22)
            }
            .background(Theme.sheet)
            .navigationDestination(isPresented: $pickLanguage) {
                LanguagePicker { lang in
                    model.myLanguage = lang
                    model.saveSettings()
                    pickLanguage = false
                }
            }
            #if os(iOS)
            .toolbar(.hidden, for: .navigationBar)
            #endif
        }
    }

    private func card<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 12, content: c)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 16))
    }

    /// A setting that saves as soon as it changes.
    private func binding<T>(_ key: ReferenceWritableKeyPath<AppModel, T>) -> Binding<T> {
        Binding(get: { model[keyPath: key] }, set: { model[keyPath: key] = $0; model.saveSettings() })
    }

    private var progress: Double {
        guard let total = book.totalScenes, total > 0, let p = position else { return 0 }
        return min(1, Double(p.sceneN) / Double(total))
    }
    private var chapterLabel: String? {
        guard let content, let p = position, let i = content.chapterNumber(for: p.sceneN) else { return nil }
        return "Chapter \(i) of \(content.realChapters.count)"
    }
}

/// "My language" — asked once (first Translate), changeable in Aa.
struct LanguagePicker: View {
    let pick: (String) -> Void
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                Text("My language").font(Theme.ui(22, .medium)).foregroundStyle(Theme.text).padding(.top, 22)
                Text("Translations and word cards will use it.").font(Theme.ui(14)).foregroundStyle(Theme.secondary)
                    .padding(.bottom, 12)
                ForEach(Languages.all, id: \.self) { l in
                    Button { pick(l) } label: {
                        Text(l).font(Theme.ui(16)).foregroundStyle(Theme.text)
                            .padding(.horizontal, 14).frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20).padding(.bottom, 30)
        }
        .background(Theme.sheet)
    }
}
