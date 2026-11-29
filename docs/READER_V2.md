# Reader v2 — final design (2026-11-29, agreed with user before build) — BUILT in cp-022

Principle: the app is for reading. The text is the focus; controls are few, quiet and always in the same place.
No hidden gestures.

## Removed
- tap a word → pronunciation bubble, double-tap, hold-to-ask, the gestures intro screen.
  (Mic hold-to-talk stays inside the chat panel.)

## Top bar (always visible, slim, low contrast)
- left: back to shelf
- centre: chapter name; under it a hairline bar = how much of the CURRENT chapter is read.
  Colours: track barely visible (white ~6%), fill = accent at low opacity — never draws the eye.
- right: ☰ Contents · Aa Settings
- (fade-on-scroll: on hold)

## Contents (☰)
- table of contents in its real hierarchy (parts → chapters → sections, from the book's headings),
  current position marked, tap → jump. No ticks. Fix: current Contents does not work — find why.

## Settings (Aa)
- text size · line spacing · focus area (on/off, position, size) · side buttons left/right · my language
- settings saved in `user_settings` (synced across devices)

## Focus area (new)
- A soft horizontal band where the reader reads. Inside: text at full brightness on a very faint tint.
  Outside: text slightly dimmer. Soft gradient edges, nothing hard. Never a box, never blur.
- Default: iPad ≈ upper-middle of the screen (band centre ~38% from top, ~30% of screen tall);
  iPhone ≈ middle (centre ~45%, ~35% tall). Adjustable in Aa (position + size, or off).
- The paragraphs inside the band are "what I'm reading": the AI gets them as context, and the saved
  reading position is the band, not the top of the screen.

## Side buttons (vertical, bottom of the right edge; left via Aa)
- ✦ AI (icon only, no text) → chat panel
- ▶ Listen → becomes ■ Stop while playing. (Voice quality: storyteller voices are on hold this release.)
- semi-transparent; full when the reader stops scrolling

## Select text
- long-press + drag handles: a word, a line, several lines
- one word → **Meaning** · **Read aloud** · **Ask AI**
- more than a word → **Ask AI** (sends straight away: "what does this mean in the context of this book",
  answer in the chat panel, follow-ups possible) · **Read aloud** · **Translate** (into my language — also
  answered in the AI panel)
- "my language" asked once (first Translate), saved in settings

## Word card (Meaning)
- word + pronunciation (syllables, "sounds like", speaker) · meaning (and what it means in this sentence)
  · picture · etymology · similar words · translation in my language · how to use it (examples)
- bottom: **Add to my words** · **Ask AI**
- cards are generated once per word + language and shared (cheap); saved words are per user
- home has a bottom bar: **Books** · **Words**. Words = all saved words, tap → card. A few default words
  from the user. Later (big focus): practice by swiping cards left/right.

## Later
- storyteller voice with word highlighting (samples first), bookmarks, fade-on-scroll top bar
