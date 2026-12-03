# Discuss — think about what you've read, and learn to write it well (2026-12-03)

**Where:** a third tab on the home screen (Books · Words · **Discuss**), and inside a book: Contents → Discuss.

**Topics** (`POST /discuss/topics`, table `discussion_topics`): 2–3 per *finished* chapter — big ideas, deeper meaning,
character motives, at most one "what would you do". Made once per book by deepseek-flash from the chapter text and the
spoiler-free summary before it, and shared by every reader (cheap). Up to 3 chapters per call (`more` → call again).

**Vincent** (`POST /discuss/chat`, SSE): a well-read friend. Asks for your view first; challenges it ONLY with a real
point (the text, a counter-example, a hidden assumption) — a solid point gets agreement and a harder follow-up; a wrong
fact gets corrected with the moment in the book. Knows the book only up to the end of the topic's chapter. Never
comments on your writing. **Talk** (headphones) = the same conversation by voice (TalkEngine), no coach; the spoken
lines are added to the discussion when you finish.

**Practice mode** (toggle in the composer, remembered): every message you send also goes to the **writing coach**
(`POST /discuss/tutor`, deepseek-v4-pro, in parallel — never holds up Vincent):
- a score out of 100 = clarity + concise + structure + words (25 each, summed on the server). Scored on the text alone
  (your history shapes the verdict, never the score), temperature 0, against three anchor examples (90 / 63 / 32):
  the same text scores within ~6 points run to run (measured: 63,57,57,57,57 and 94×5)
- your own text, marked: **filler** struck through, **key** underlined, **weak** dotted (+ the fix) — marks are exact
  quotes from your text, validated on the server and found again in the app
- a **cleaner** version (always shorter — "15 words instead of 34"), better words, one of your practice words in one of
  your sentences, and the ONE thing to work on next
- **habits**: up to 3 per piece from a fixed list (filler openers, hedging, repetition, buried point…). The server
  counts them in `writing_profile`, gives the coach your most frequent ones, and the card says "again · 5×".
  Goal stored per writer: "clean, short, direct — like a CEO writing to their team".
- Under 12 words: no score. Every scored piece is kept (`writing_attempts`) → the **Your writing** card on the Discuss
  tab: recent average, trend, last scores, the habits you're working on.

**The composer:** a multi-line box (iPhone/iPad: ↩ = new line, ⌘↩ = send — Mac behaviour not yet checked by hand), word count, Send puts the keyboard away and the view
scrolls to the coach's card when it arrives. Full screen on iPhone/iPad, a window-sized sheet on the Mac.

**Conversations** are saved (`discussions`, your own rows) — open a topic again to continue.

**Context limits:** Vincent and the topic maker see up to 16,000 characters of a chapter (start + end; a long chapter
is abridged and Vincent is told so — he won't deny a fact he can't see). Cost: coach ≈ $0.0013 per message, Vincent ≈
$0.0002 per reply, topics ≈ $0.0005 per chapter (shared).
