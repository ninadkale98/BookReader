# Words — final design (agreed 2026-11-30; built 2026-11-30, see Status at the end)

**Goal (user):** actually learn the words I save and use them in real life — but it must feel like swiping, never
like homework. No sessions, no typing, no speaking drills. Simple, clear, smart: the app decides, I just swipe.

## 0. Two kinds of word lists — practised separately
- **My words** — the words I saved while reading, plus my own: **Add a word** (top of the Words tab) → type a word or phrase (and, optionally, where I saw it) → its card → Add to my words.
- **Bundles** — situation word lists made by us, from the user's own book *The Book of Vocabulary for Every Moment*
  (`docs/artifacts/vocabulary-for-every-moment.pdf`; the user is the author — its meanings can be used as they are).
  10 bundles: Workplace · Social & casual · Academic · Travel · Problem solving · Health · Money · Emotional ·
  Formal events · Hobbies — each with words, phrasal verbs and idioms (≈ 75 entries per bundle, ≈ 750 in all).
- The Words tab shows **My words** and the **bundles** as cards. **Tap one → its own swipe feed opens** (only that
  list). Never mixed. Same learning structure for every list (cards, word page, three stages, Vincent).
- **Browse** (optional, not the default): a button inside a list opens it as a plain dictionary to scroll — tap any
  entry → the word page.

## 1. A list's swipe feed
- Open a list → straight into its feed of cards. Swipe as many or as few as you like; no start, no end, no score screen.
- Top of the feed: **5 new · 12 learning · 30 known** (for that list) and a **Talk with Vincent** button (§4).
- The app picks the next word and the kind of card (§3); nothing to plan or choose.

### Card types (mixed automatically)
1. **Learn card** — only the **word**, big, and a **speaker** (Vincent says it). No picture, no meaning.
   Swipe right = I know it · left = not yet · **tap = open the word page** (§2).
2. **Fill the gap** — a sentence with the word missing; 3–4 words to tap. Instant feedback (green / shows the right
   one), then swipe on. **Always new (AI, every time):** a fresh sentence and fresh wrong options each time — mostly
   everyday life, sometimes from your book. Wrong options are the same kind of word and close enough to need
   thought; exactly one fits.
3. **Word around the word** — a quick card to read, no question: common partners ("*make* a decision", not
   "*do* a decision"), similar / opposite words, polite vs casual, a confusing pair if there is one.
   **Also always new (AI):** a different angle / examples each time.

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
- **The whole list** — the button on a list's feed (My words or a bundle): Vincent picks 3–4 of its Learning words (or tap chips to choose the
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
- Word card votes (user, 2026-12-01): every card is shared (one per word + language). Under the card: "Was this card
  helpful?" 👍 / 👎 (`POST /words/card/vote`). 👍 keeps the card for good (`liked`, counted); 👎 on a card nobody
  liked clears its text (the picture stays, the old text is kept in `disliked_card`) and a new one is made at once —
  the AI is told the reader found the old one unhelpful. A 👎 on a liked card is only counted.
- `word_cards` (shared, made once per word by DeepSeek): `usage` (everyday sentences) and `etymology` for the word
  page.
- **Feed cards are generated live:** `POST /words/feed` returns the next ~10 cards (fill-the-gap and word-around)
  for the words that are due, in ONE DeepSeek call (≈ $0.0005 per batch). The app fetches the next batch in the
  background while you swipe, so cards appear instantly. Each request includes the last few sentences shown for
  each word (`saved_words.recent`) with "never repeat these", plus a little randomness, so nothing repeats.
- **Underline while reading is pure code — no AI, no server calls:** when a chapter is laid out, the reader
  finds your Learning words in the text (simple word forms too: reluctant/reluctantly, decide/decided/deciding)
  and adds a faint dotted underline attribute. One quick pass per chapter, redone only when your words change.
- Cost: well under a cent per word, once. Vincent talks use today's Talk mode (≈ $0.001–0.002 per answer).
- Widget: WidgetKit extension + App Group shared store with the current Learning words.
- Built for everyone (kids, grandparents): big tap targets, no typing anywhere.

## Build order
1. Learn card (word + speaker) + the word page (§2.1–2.5) + three stages + smart feed.
2. Fill the gap + word around the word cards.
3. Talk about this word (per word) and Talk with Vincent (all my words).
4. Faint underline while reading + "Still remember?".
5. Widget.

## Status — built 2026-11-30 (local commits, not pushed)
- **Bundles:** 12 from the book (it has 12, not 10: + Life changes, Emergencies), 880 entries —
  `backend/scripts/bundles_import.py` → `backend/data/bundles.json` → tables `bundles`, `bundle_entries`
  (migration `20261130000012_words_v2.sql`). The book's own typos were fixed in the import (Run down / Cash out,
  Get over / Fall for, "nundated").
- **Progress:** `word_progress` (user, list, word, stage, due_at, right_days, recent) — `saved_words` unchanged.
  Rules in one function: `Learning.apply` (app/HelloBook/Services/WordsStore.swift).
- **Feed / word page / Browse:** `WordFeedView.swift`, `WordsView.swift`, `WordCardView.swift` (+ entry source,
  "Still remember?").
- **AI cards:** `POST /words/feed` — one DeepSeek call per batch (≈4 s, fetched ahead), then a second check drops
  any fill-the-gap card where another option also fits.
- **Vincent:** `POST /words/talk` (streamed) + `/words/talk/summary` → words used well count toward Known.
- **Underline while reading:** regex over the text (simple word forms), attributes only; tap → Still remember?
- **Widget:** on git branch `widget` only. Before it can ship: register bundle ID `com.ninadkale.hellobook.widget`
  and App Group `group.com.ninadkale.hellobook` (developer.apple.com → Identifiers), enable App Groups on
  `com.ninadkale.hellobook` too; then merge the branch.
- Tests: testWordsFeed, testWordsAICards, testWordTalk, testLearningUnderline (the last three need the local server).

