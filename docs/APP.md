# Hello Book — app plan

One SwiftUI app for **iPhone, iPad and Mac** (iOS 17+, macOS 14+), design = artifact 002 (`docs/artifacts/002-design-spec.txt`).

## Architecture
- **Account:** silent account (D22). On launch: read `{email,password}` from iCloud Keychain (synchronizable) → if missing, `POST /account/silent` and save → sign in to Supabase (supabase-swift). Each device has its own session.
- **Data:** Supabase directly (RLS) for books, chapters, scenes (paged — PostgREST caps rows), notes, reading_positions, user_settings, chat_messages. Book content cached on device (JSON) after first open → fast + offline reading.
- **Backend (bookreader-api.fly.dev):** upload PDF, transcribe, chat (SSE), images.
- **In the app only:** Supabase URL, publishable key, API URL. No secrets.

## Screens (artifact 002)
1 First launch · 2 Shelf · 3 Getting the book ready · 4 Gestures (once) · 5 Reading (continuous scroll) · 6 Tap a word · 7 Settings (double-tap) · 8 Contents · 9 Hold to ask · 10 Answers (+ pictures from the agent)

## Differences from the artifact (decided)
- No auto-spoken answers / "Hear again" (D24). Words appear after release, not live (D25).
- Whole book is processed before reading opens (~25 s for a novel); progress shown as steps, not "start after chapter 1".
- The chat shows the agent's pictures.
- "Front matter" is not counted as a chapter; books without chapters get "Pages 1–10" sections (backend TODO).
- Mac: click = tap, click-and-hold = hold, double-click = Settings, trackpad/wheel scroll; iPad/Mac: reading column max ~680 pt.

## Milestones
1. **Foundation:** project (XcodeGen), theme (Graphite, Lexend/Literata), silent account, shelf, upload + processing screen, reading screen with exact position save/restore, Settings, Contents. Builds for iOS + macOS from day one.
2. **Understanding:** tap a word (Apple voice + syllables + sounds-like), tap ✦ or the mic to ask by voice (it listens and sends itself after ~1 s of quiet; 🔒 keeps listening through pauses for long thoughts; nothing said in 8 s → back to typing, the window stays open; record → /transcribe → /chat stream), chat history grouped by day/chapter, Explain simpler, typed follow-ups, pictures.
3. **Polish:** iPad + Mac layouts, gestures screen, covers fallback, offline cache, error states.

Each milestone ends with simulator/Mac screenshots in `out/app-screens/` and a checkpoint.

**Mac reader (2026-12-03):** no window title bar ("‹ Hello Book") while reading — the window's buttons stay; in a wide
window (≥ 860 pt) the AI is docked on the right (VS Code style, 360–440 pt) instead of over the text. Local Mac test
builds: launch with `-hbNoKeychain` (account + session in ~/Library/Application Support/HelloBook-dev, never the
keychain) and `-hbChatOpen` / `-hbOpen <title>` / `-hbDiscuss` to get to a screen without clicking.
