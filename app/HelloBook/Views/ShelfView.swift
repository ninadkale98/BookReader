import SwiftUI

/// Screen 2 — home. Big card = the book read most recently; "Your books" = the rest, newest first;
/// "Free library" = books everyone can read without uploading anything.
struct ShelfView: View {
    @EnvironmentObject var model: AppModel
    let addBook: () -> Void
    let open: (Book) -> Void
    @State private var account = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                HStack(alignment: .firstTextBaseline) {
                    Text(model.positions.isEmpty ? "Start reading" : "Pick up where you left off")
                        .font(Theme.ui(28, .medium)).foregroundStyle(Theme.text)
                    Spacer()
                    Button { account = true } label: {
                        Image(systemName: model.appleLinked ? "person.crop.circle.fill" : "person.crop.circle")
                            .font(.system(size: 22)).foregroundStyle(Theme.secondary).frame(width: 40, height: 40)
                    }
                    .buttonStyle(.plain).accessibilityLabel("Account").accessibilityIdentifier("account")
                }
                .padding(.top, 12)
                let cur = model.currentBook
                if let cur { hero(cur) }
                section("Your books", model.ownBooks.filter { $0.id != cur?.id }, add: true)
                let free = model.libraryBooks.filter { $0.id != cur?.id }
                if !free.isEmpty { section("Free library", free, add: false) }
            }
            .padding(24).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity)
        }
        .background(Theme.background)
        .sheet(isPresented: $account) { AccountSheet().environmentObject(model).hbSheet([.medium, .large], close: false, width: 480) }
        .refreshable { try? await model.refresh() }
        .task { try? await model.refresh() }
    }

    private func section(_ title: String, _ items: [Book], add: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(Theme.ui(18, .medium)).foregroundStyle(Theme.text)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100, maximum: 150), spacing: 16, alignment: .top)],
                      alignment: .leading, spacing: 20) {
                ForEach(items) { b in
                    Button { if b.isReady { open(b) } } label: { tile(b) }.buttonStyle(.plain)
                }
                if add { Button(action: addBook) { addTile }.buttonStyle(.plain) }
            }
        }
    }

    private func hero(_ b: Book) -> some View {
        Button { open(b) } label: {
            HStack(alignment: .top, spacing: 18) {
                Cover(book: b).frame(width: 96, height: 140)
                VStack(alignment: .leading, spacing: 8) {
                    Text(model.positions[b.id] == nil ? (b.isPublic ? "FREE BOOK" : "NEW") : "NOW READING").font(Theme.ui(11, .medium)).kerning(1.4).foregroundStyle(Theme.accent)
                    Text(b.displayTitle).font(Theme.ui(22, .medium)).foregroundStyle(Theme.text).lineLimit(2)
                    if let a = b.author { Text(a).font(Theme.ui(15)).foregroundStyle(Theme.secondary).lineLimit(1) }
                    Text(model.positions[b.id] == nil ? "\(model.chapters[b.id]?.filter { !$0.isFrontMatter }.count ?? 0) chapters" : model.chapterLabel(of: b)).font(Theme.ui(14)).foregroundStyle(Theme.dim)
                    ProgressView(value: model.progress(of: b)).tint(Theme.accent).padding(.top, 4)
                    Text(model.positions[b.id] == nil ? "Start reading" : "Resume").font(Theme.ui(15, .medium)).foregroundStyle(Theme.onAccent)
                        .padding(.horizontal, 20).frame(height: 42).glass(Capsule(), tint: Theme.accent, interactive: false).padding(.top, 6)
                }
            }
            .padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 20))
        }.buttonStyle(.plain)
    }

    private func tile(_ b: Book) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Cover(book: b).aspectRatio(0.68, contentMode: .fit)
                .overlay { if !b.isReady { statusBadge(b) } }
            Text(b.displayTitle).font(Theme.ui(13, .medium)).foregroundStyle(Theme.text).lineLimit(2)
            Text(b.isReady ? (model.positions[b.id] == nil ? "Not started" : model.chapterLabel(of: b)) : statusText(b))
                .font(Theme.ui(12)).foregroundStyle(Theme.dim).lineLimit(1)
        }
    }

    private func statusText(_ b: Book) -> String {
        switch b.status { case "rejected": "Can’t be read"; case "failed": "Failed — retry"; default: "Getting ready…" }
    }
    private func statusBadge(_ b: Book) -> some View {
        ZStack { Color.black.opacity(0.55); if b.status == "queued" || b.status == "processing" { ProgressView().tint(Theme.text) } }
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var addTile: some View {
        VStack(alignment: .leading, spacing: 6) {
            RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.dim, style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                .aspectRatio(0.68, contentMode: .fit)
                .overlay(Image(systemName: "plus").font(.system(size: 26)).foregroundStyle(Theme.accent))
            Text("Add PDF").font(Theme.ui(13, .medium)).foregroundStyle(Theme.accent)
        }
    }
}

/// Cover = first page of the PDF; if it can't load, a colour block with the title in Literata.
struct Cover: View {
    @EnvironmentObject var model: AppModel
    let book: Book
    @State private var url: URL?

    var body: some View {
        ZStack {
            fallback
            if let url {
                AsyncImage(url: url) { img in img.resizable().scaledToFill() } placeholder: { Color.clear }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: book.coverPath) { if let p = book.coverPath { url = await model.coverURL(p) } }
    }

    private var fallback: some View {
        let palette: [UInt32] = [0x2E4A47, 0x4A3B2E, 0x3B2E4A, 0x2E3B4A, 0x4A2E3B]
        let c = palette[abs(book.id.hashValue) % palette.count]
        return ZStack(alignment: .topLeading) {
            Color(hex: c)
            VStack(alignment: .leading, spacing: 4) {
                Text(book.displayTitle).font(Theme.cover(15)).foregroundStyle(Theme.text).lineLimit(4)
                if let a = book.author { Text(a).font(Theme.cover(10)).foregroundStyle(Theme.secondary).lineLimit(2) }
            }.padding(10)
        }
    }
}
