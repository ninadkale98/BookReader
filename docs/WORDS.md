# Words — final design (agreed 2026-11-30, not built yet)

**Goal (user):** actually learn the words I save and use them in real life — but it must feel like swiping, never
like homework. No sessions, no typing, no speaking drills. Simple, clear, smart: the app decides, I just swipe.

## 1. The Words tab = a swipe feed
- Open Words → straight into a feed of cards. Swipe as many or as few as you like; no start, no end, no score screen.
- Top of the tab: **5 new · 12 learning · 30 known** and a **Talk with Vincent** button (§4).
- The app picks the next word and the kind of card (§3); nothing to plan or choose.

### Card types (mixed automatically)
1. **Learn card** — only the **word**, big, and a **speaker** (Vincent says it). No picture, no meaning.
   Swipe right = I know it · left = not yet · **tap = open the word page** (§2).
2. **Fill the gap** — the real sentence from *your* book with the word missing; 3–4 words to tap.
   Instant feedback (green / shows the right one), then swipe on.
3. **Word around the word** — a quick card to read, no question: common partners ("*make* a decision", not
   "*do* a decision"), similar / opposite words, polite vs casual, a confusing pair if there is one.

(Picture → word, listen → word, meaning → word quizzes, typing and "say a sentence" drills: left out on purpose.)

## 2. The word page (tap a learn card, or any saved word)
One scrolling page, in this order:
1. **Picture** (the word card's picture).
2. **Meaning** — very simple English.
3. **Meaning in my language** (from "My language").
4. **How you'd use it** — 2–3 everyday sentences, plus the sentence from the book where you found it.
5. **Where the word comes from** — the etymology as a tiny story (2–3 sentences).
6. **Talk about this word** — Vincent teaches this one word in a short voice chat: explains it, gives a real-life
   example, asks you a question you can answer using the word, gently corrects. Same Talk mode (pause to send,
   talk over him to interrupt).

## 3. Three stages that move by themselves
**New → Learning → Known.** Never set by hand.
- New: just saved; shown as learn cards and word-around-word cards.
- Learning: after the first swipe or tap; gets fill-the-gap cards; comes back on a spaced schedule
  (next day, 3 days, a week…; missed → sooner).
- **Known: answered right on two different days** (a correct fill-the-gap, a "know it" swipe after the first day,
  or using the word well with Vincent). A miss drops it back to Learning.
- Known words come back now and then (≈ monthly) so they stay known.

## 4. Talk with Vincent
- **Per word** — on the word page (§2.6).
- **All my words** — the Words tab button: Vincent picks 3–4 of your Learning words (or tap chips to choose the
  words you want), chats about your day or the book, uses each word naturally and asks questions that invite you to
  use it. Voice only. At the end: "You used *reluctant* and *defiant* 👍" — words used well count toward Known.

## 5. Outside the Words tab
- **While reading:** words you're learning get a **faint dotted underline** (nothing pops up, reading is never
  interrupted). Tap it → the word page opens in **"Still remember?"** mode: meaning hidden until you tap; counts as
  a review.
- **Widget (home / lock screen):** one of your Learning words + its short meaning, changing a few times a day;
  medium size adds the book sentence. Tap → the word page.

## 6. Data & cost
- `saved_words` gains: `stage` (new/learning/known), `due_at`, `right_days` (dates answered right), `last_seen`.
  (Replaces today's `known` / `learning` counters.)
- `word_cards` (shared, made once per word by DeepSeek): `usage` (everyday sentences), `etymology`, `around`
  (partners, similar, opposite, register, confusing pair), `gap_options` (wrong options for fill-the-gap).
  Fill-the-gap uses the saved word's own book sentence.
- Cost: well under a cent per word, once. Vincent talks use today's Talk mode (≈ $0.001–0.002 per answer).
- Widget: WidgetKit extension + App Group shared store with the current Learning words.
- Built for everyone (kids, grandparents): big tap targets, no typing anywhere.

## Build order
1. Learn card (word + speaker) + the word page (§2.1–2.5) + three stages + smart feed.
2. Fill the gap + word around the word cards.
3. Talk about this word (per word) and Talk with Vincent (all my words).
4. Faint underline while reading + "Still remember?".
5. Widget.
