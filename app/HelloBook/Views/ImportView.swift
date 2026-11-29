import SwiftUI

/// Screen 3 — upload, then wait while the backend turns the PDF into a book (~25 s for a novel).
struct ImportView: View {
    @EnvironmentObject var model: AppModel
    let pdf: Data
    let filename: String
    let done: (Book?) -> Void

    @State private var step = 0            // 0 upload · 1 queued · 2 processing · 3 ready
    @State private var book: Book?
    @State private var error: String?
    @State private var task: Task<Void, Never>?
    private let steps = ["Uploading", "Reading the pages", "Making it easy to read", "Ready"]

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            HStack { Spacer(); Button { task?.cancel(); done(nil) } label: {
                Image(systemName: "xmark").font(.system(size: 18, weight: .medium)).foregroundStyle(Theme.secondary)
                    .frame(width: 44, height: 44)
            }.buttonStyle(.plain).accessibilityLabel("Cancel") }
            Spacer()
            Text("Getting your book ready").font(Theme.ui(28, .medium)).foregroundStyle(Theme.text)
            Text(book?.displayTitle ?? filename).font(Theme.ui(15)).foregroundStyle(Theme.secondary).lineLimit(2)
            ProgressView(value: Double(step), total: 3).tint(Theme.accent)
            VStack(alignment: .leading, spacing: 12) {
                ForEach(0..<4) { i in
                    HStack(spacing: 10) {
                        Image(systemName: i < step || step == 3 ? "checkmark.circle.fill" : (i == step ? "circle.dotted" : "circle"))
                            .foregroundStyle(i <= step ? Theme.accent : Theme.dim)
                        Text(steps[i]).font(Theme.ui(16)).foregroundStyle(i <= step ? Theme.text : Theme.dim)
                    }
                }
            }
            if let error {
                Text(error).font(Theme.ui(15)).foregroundStyle(Color(hex: 0xE08A7B))
            }
            Spacer()
            Button(step == 3 ? "Start reading" : "Almost ready…") { done(book) }
                .buttonStyle(PillButton(filled: step == 3)).disabled(step != 3)
                .frame(maxWidth: .infinity)
        }
        .padding(24).frame(maxWidth: 560).frame(maxWidth: .infinity)
        .background(Theme.background.ignoresSafeArea())
        .onAppear { task = Task { await run() } }
    }

    private func run() async {
        do {
            var b = try await model.api.upload(pdf: pdf, filename: filename)
            book = b
            step = 1
            while !Task.isCancelled {
                switch b.status {
                case "ready":
                    step = 3; try? await model.refresh(); return
                case "rejected", "failed":
                    error = b.statusReason ?? "This PDF couldn’t be turned into a book."; try? await model.refresh(); return
                case "processing": step = 2
                default: break
                }
                try await Task.sleep(for: .seconds(2))
                b = try await model.api.book(b.id)
                book = b
            }
        } catch is CancellationError {
        } catch {
            self.error = AppModel.friendly(error)
        }
    }
}
