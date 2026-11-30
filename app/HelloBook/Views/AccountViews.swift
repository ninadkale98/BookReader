import AuthenticationServices
import SwiftUI

/// The Sign in with Apple button + what happens after it (link, or switch to the Apple ID's own account —
/// asking first if this account has books of its own). Used by onboarding, the account sheet and re-sign-in.
struct AppleSignInBlock: View {
    @EnvironmentObject var model: AppModel
    var onDone: () -> Void = {}
    @State private var nonce = ""
    @State private var busy = false
    @State private var error: String?
    @State private var ask: Int?          // own books on this account, when the Apple ID has another account

    var body: some View {
        VStack(spacing: 12) {
            SignInWithAppleButton(.signIn) { req in
                let n = AppleSignIn.nonce()
                nonce = n.raw
                req.requestedScopes = [.fullName, .email]
                req.nonce = n.hashed
            } onCompletion: { result in
                switch result {
                case .success(let auth): Task { await handle(auth) }
                case .failure(let e):
                    if (e as? ASAuthorizationError)?.code != .canceled { error = "Sign in didn’t work. Please try again." }
                }
            }
            .signInWithAppleButtonStyle(.white)
            .frame(height: 50).frame(maxWidth: 380)
            .clipShape(Capsule())
            .disabled(busy)
            .overlay { if busy { ProgressView().tint(.black) } }
            .accessibilityIdentifier("signInWithApple")
            if let error { Text(error).font(Theme.ui(14)).foregroundStyle(Color(hex: 0xE08A7B)).multilineTextAlignment(.center) }
        }
        .confirmationDialog("This Apple ID already has a Hello Book account", isPresented: Binding(get: { ask != nil }, set: { if !$0 { ask = nil } }),
                            titleVisibility: .visible) {
            Button("Switch to that account") { Task { await switchNow() } }
            Button("Cancel", role: .cancel) { model.appleSwitch = nil }
        } message: {
            Text("Switching shows that account’s books, words and settings. The \(ask ?? 0) book\(ask == 1 ? "" : "s") you added here stay on this device’s account.")
        }
    }

    private func handle(_ auth: ASAuthorization) async {
        busy = true; error = nil
        defer { busy = false }
        do {
            switch try await model.signInWithApple(auth, nonce: nonce) {
            case .done, .switchNow: onDone()
            case .askFirst(let n): ask = n
            }
        } catch {
            self.error = AppModel.friendly(error)
        }
    }

    private func switchNow() async {
        busy = true
        defer { busy = false }
        do { try await model.confirmAppleSwitch(); onDone() } catch { self.error = AppModel.friendly(error) }
    }
}

/// Shelf → person button: who you're signed in as, or Sign in with Apple.
struct AccountSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack {
                Text("Account").font(Theme.ui(22, .medium)).foregroundStyle(Theme.text)
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.secondary)
                        .frame(width: 34, height: 34).glass(Circle())
                }.buttonStyle(.plain).accessibilityLabel("Close")
            }
            if model.appleLinked {
                HStack(spacing: 14) {
                    Image(systemName: "apple.logo").font(.system(size: 22)).foregroundStyle(Theme.text)
                        .frame(width: 48, height: 48).background(Theme.input, in: Circle())
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.appleName ?? "Signed in with Apple").font(Theme.ui(17, .medium)).foregroundStyle(Theme.text)
                        Text(model.appleName == nil ? "Your library is on all your devices." : "Signed in with Apple")
                            .font(Theme.ui(14)).foregroundStyle(Theme.secondary)
                    }
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
            } else {
                Text("Sign in with Apple to keep your library, words and reading places on your iPhone, iPad and Mac.")
                    .font(Theme.ui(16)).foregroundStyle(Theme.secondary)
                AppleSignInBlock { }.frame(maxWidth: .infinity)
            }
            VStack(alignment: .leading, spacing: 8) {
                Label("Books you add are private — only you can see them.", systemImage: "lock")
                Label("The free library is open to everyone.", systemImage: "books.vertical")
            }
            .font(Theme.ui(14)).foregroundStyle(Theme.dim)
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Theme.sheet)
        .task { await model.refreshAccount() }
    }
}
