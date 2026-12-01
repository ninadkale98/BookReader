import SwiftUI
#if os(macOS)
import AppKit
#endif

/// ✕ — every pop-up has one (user, 2026-12-01: swiping down / tapping outside isn't obvious). Esc closes it on the Mac.
struct CloseButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.secondary)
                .frame(width: 34, height: 34).glass(Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .accessibilityLabel("Close")
        .accessibilityIdentifier("close")
    }
}

/// Every sheet: a slim bar with ✕ (it pushes the content down instead of covering a corner button), the detents on
/// iPhone/iPad, and on the Mac a size that always fits inside the app's window — the content scrolls instead of the
/// pop-up growing past the window (user, 2026-12-01).
struct SheetChrome: ViewModifier {
    var detents: Set<PresentationDetent>
    var close: Bool
    var width: CGFloat
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if close {
                    HStack { Spacer(); CloseButton { dismiss() } }
                        .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 2)
                }
            }
            .presentationDetents(detents)
            .presentationBackground(Theme.sheet)
            #if os(macOS)
            .frame(minWidth: min(420, width), idealWidth: width, maxWidth: width + 160,
                   minHeight: min(300, Self.windowHeight), idealHeight: min(640, Self.windowHeight), maxHeight: Self.windowHeight)
            #endif
    }

    #if os(macOS)
    /// The app window's content height, less a margin: a sheet never reaches past the window.
    static var windowHeight: CGFloat {
        let w = NSApp.mainWindow ?? NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible && !$0.isSheet }
        return max(320, (w?.contentLayoutRect.height ?? 760) - 48)
    }
    #endif
}

extension View {
    /// The standard pop-up: ✕, detents, and a window-sized frame on the Mac.
    func hbSheet(_ detents: Set<PresentationDetent> = [.large], close: Bool = true, width: CGFloat = 560) -> some View {
        modifier(SheetChrome(detents: detents, close: close, width: width))
    }
}
