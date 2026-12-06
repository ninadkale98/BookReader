# AI agent ("hold to ask") — design draft

Status: **simple version built** (`/transcribe`, `/chat`: paragraph + message → streamed answer). Full agent design postponed (TODO). Prices checked 2026-11-28 (sources at the bottom).

## Agent v2 — BUILT 2026-12-06 (`backend/app/agent.py`; replaces v1 below)

Why: answers were short and shallow (user, 2026-12-06), it guessed facts ("about 200 pages"), and it often got the
wrong paragraph (the app sent where the panel was OPENED, not where the reader was when they pressed Send).

**Model:** `deepseek-v4-pro` with **thinking on** (`AGENT_MODEL` env to change). Voice and "Explain simpler" use
`reasoning_effort: low`. Tools work with thinking on; the tool-round assistant message carries `reasoning_content`.

**Context, ordered least → most changing so DeepSeek's prefix cache works:**
| Part | What | Changes |
|---|---|---|
| A | instructions + book card: title, author, **real length** (PDF pages / words), every chapter marked read / here / not read, % through | per book |
| B | story so far: section notes (`book_digest`) + people + recap, up to the start of part C | per chapter |
| C | **the current chapter's own text** from its start to the last paragraph on screen (last 60k chars if longer) | grows as they read |
| D | last 8 chat turns + the question + which paragraphs are on screen | every question |

**Story notes are made once per book right after upload** (`digest.digest_book`, deepseek-flash, ≈ $0.03–0.10, shared);
if a reader gets ahead of them, the chat fills the gap in the background for the next question.

**Tools:** `search_book` → `search_scenes` RPC (English stemming, any-word, ranked; migration `…020_search_scenes`),
`read_book` (≤ 40 paragraphs), `story_notes`, `draw`. "Show me a picture" starts the picture server-side (no forced tool).

**Answer style:** explain, don't restate (meaning → why it matters → how it connects); length follows the question
(1–3 sentences for a word, ~80–180 words for "what does this mean", 200–450 for "in detail"); facts only from the
card / text / tools; plain text with **bold** and "•" (the app renders inline markdown).

**App:** `ChatController.whereNow` re-reads the screen at Send; if the reader scrolled since the panel opened, the
question is about what's on screen now.

**Test set:** `backend/scripts/agent_eval.py` — 8 real questions (Republic, Animal Farm, Gatsby), nothing saved; prints
answer, tools, tokens (cached), cost, time. 2026-12-06: v2 ≈ $0.001–0.007 and 6–16 s to first words per question
(v1: $0.0001–0.0008, 1–3 s), with much deeper answers and the right facts.

## Agent v1 (minimal) — approved and BUILT 2026-11-29 (`backend/app/agent.py`, live on Fly)

**Shape:** one endpoint (`POST /chat`, streaming), one model (deepseek-flash, thinking off), **3 tools**, at most **3 tool rounds** per question. No classifier, no vector DB, no long-term memory yet.

**What the model always gets (cheap, fixed size):**
1. System prompt: "Your teacher" persona; answer in the user's language and script; simple words; short unless asked.
2. Book card: title, author, chapter list (titles only), and where the reader is (chapter N, paragraph n of total).
3. **In focus:** the paragraphs currently on screen (app sends `focus_from..focus_to`; server reads the exact text, max ~1,500 words).
4. **Recent chat** for this book: last 6 messages, so follow-ups ("explain simpler", "and the next line?") work.
5. The user's question (+ the quoted line if they selected one).

**Tools (the model decides when to call them):**
| Tool | Does | Limit |
|---|---|---|
| `read_book(from_n, to_n)` | exact paragraphs anywhere in the book ("what happened in the last chapter?") | ≤ 30 paragraphs per call |
| `search_book(query)` | Postgres full-text search over the book → best matching paragraphs with their numbers | **only up to the reader's position** (no spoilers) unless the user asks about later parts |
| `draw(explain, context)` | the existing image pipeline (DeepSeek writes a text-free scene → FLUX) | ≤ 1 image per answer |

General questions ("who was Napoleon?") → the model just answers; no tool needed.

**Streaming to the app (SSE):** `delta` (text pieces) · `tool` ("searching the book…") · `image` (path, arrives when ready) · `done` (full text, cost).

**Cost guard:** ~3–6k input tokens per question (mostly cache hits) + ≤ 1 image → **≈ $0.001 without image, ≈ $0.0016 with**. Existing per-user daily cap applies.

**Saved:** both messages in `chat_messages` (with paragraph in focus, tool calls, image path), cost in `usage_events`.

**Not in v1 (later):** whole-book summaries / "story so far", memory across books, web search, spoken answers, Marathi, choosing a better image model per question.

**Decided (2026-11-29):**
1. No spoilers — tools see the book only up to the reader's position; the model must not use its own knowledge of later plot either.
2. Pictures — the AI decides when a picture explains better; if the reader asks (any language) or the app sends `want_image=true`, a picture is guaranteed (forced tool call). Max 1 per answer.
3. Memory — last 6 messages of this book's chat.
4. Persona — not a "teacher": a companion whose only job is to help the reader understand the book, as easy as scrolling Instagram (short, light, no lectures).

**Built details:** reply language is detected in code from the latest message (English / Hinglish / Devanagari) and stated in the turn, so it doesn't drift with chat history; the on-screen paragraphs are put in the latest turn ("this" = them), the system prompt stays stable (better caching).

**Live test (Pride and Prejudice p1–60, 8 questions):** 1.6–3.9 s text, ~5.5 s with picture; $0.0001–0.0004 per answer (+$0.0007 per picture); search, spoiler refusal, forced picture, Hinglish/English/Marathi all correct. Test: `backend/tests/agent_live.py`.

## Flow
```
hold ─► record (16 kHz mono WAV, mic only while held) ─► release
     ─► POST /transcribe ─► DeepSeek ASR (auto language) ─► transcript shown in the bubble (Wispr-style)
     ─► POST /chat (SSE stream) ─► agent loop on deepseek-flash ─► answer streams in, spoken by Apple voice
                                        └─ tools: read paragraphs, search book, outline, generate image
```

## Decided (2026-11-28)
- STT: **DeepSeek ASR** (Apple on-device rejected: poor quality). Transcript after release is fine.
- Agent: keep simple for now — paragraph + message → answer; full design later.
- Images: FLUX.2 [klein] acceptable (cheapest).
- Tested: English/Hindi transcripts perfect; Marathi (synthetic voice) understandable with ~5 misspellings; Hinglish → all Devanagari. ~1.3–2.1 s per clip.

## 1. Speech → text (multilingual)
- **Apple on-device can't do it:** SpeechTranscriber/DictationTranscriber need a fixed locale and have **no Hindi** (en-IN only). So transcription runs on the server.
- **Choice: DeepSeek ASR** — `POST /v1/tools/asr`, auto-detects language, **Hindi supported**, $0.116/h ($0.058/h promo) ≈ **$0.0003 per 10-second question**. Limits: WAV/Ogg Opus only (app records 16-bit PCM WAV, not m4a), ≤120 s, ≤8 MB. No streaming → transcript appears ~1 s after release (no live words while holding).
- **Unknown:** quality on Hindi-English mixed speech and whether Hindi comes back in Devanagari or Roman. → test with 20–30 real clips vs Cloudflare Whisper-turbo ($0.0005/min) and ElevenLabs Scribe / AssemblyAI (only ones claiming native code-switching).
- Light cleanup ("um", repeats) by the agent model in the same call — keep the user's language.

## 2. The agent
- **One tool-calling loop, no separate classifier.** It always receives: book title/author, chapter, the **paragraphs in focus on screen**, reading position, and this book's recent chat (older chat summarised). It decides itself whether the question is about the paragraph, the book, or general knowledge (like ChatGPT/Claude).
- **Model:** deepseek-flash, thinking **off** (tool calls + thinking need extra state; cheap and fast). Answer in the user's language, simple words.
- **Tools** (all cheap, on our own data):
  - `get_paragraphs(from, to)` — exact text around the reader
  - `search_book(query)` — Postgres full-text search on scenes (free); limited to what the reader has already read unless asked (no spoilers)
  - `get_outline()` — chapters
  - `generate_image(prompt)` — see 3
- Chat saved in `chat_messages` (already in the DB) with language, paragraph in focus, quote, images.
- **Cost per question ≈ $0.001–0.003** (≈6k input tokens, mostly cache hits at $0.003–0.006/M; ~300 output tokens).

## 3. Images (visualise a word / idea)
- **Choice: Cloudflare Workers AI** `flux-1-schnell` (≈ $0.0005 per 512×512 image) or `flux-2-klein-4b` (≈ $0.0003); **free 10k neurons/day ≈ 230–380 images/day**. Alternatives: DeepInfra schnell ($0.000125–0.0005), Replicate/fal ($0.003).
- Agent calls it only when a picture helps; stored in Storage `book-assets/{user}/chat/…`.
- **Needs from you:** Cloudflare account ID + API token (Workers AI).

## 4. Speaking answers
- **Apple AVSpeechSynthesizer** (free, on-device, D2): has a Hindi voice (hi-IN Lekha) + ~45 languages; pick the voice from the detected language.
- DeepSeek TTS has **no Hindi** — not used. Upgrade path if Apple voices sound too robotic: Gemini Flash-Lite TTS (Hindi, ~$0.0015 per 10 s).

## Open questions
1. OK that the question appears ~1 s **after** release (no live words while holding)? Live words would need a streaming STT provider (more cost).
2. Send 10–20 short voice clips of how you actually ask (Hindi/English mix) for the STT comparison.
3. Hindi transcript in Devanagari or Roman script?
4. Cloudflare account for images (or pick another provider).

## Sources
DeepSeek pricing/ASR/TTS: api-docs.deepseek.com/quick_start/pricing, /guides/asr.md, /guides/tts.md ·
Apple: developer.apple.com/documentation/speech/speechtranscriber · Cloudflare: developers.cloudflare.com/workers-ai/platform/pricing ·
DeepInfra: deepinfra.com/black-forest-labs/FLUX-1-schnell · ElevenLabs: elevenlabs.io/pricing/api · AssemblyAI: assemblyai.com/pricing ·
Gemini TTS: aistudio.google.com/docs/pricing


## Story memory (2026-11-29)
- Every chat's system card includes **Story so far** (cached recap) and **People met so far** (top 15) up to the
  reader's position — read from `book_digest` / `book_recaps` only (`story_state(generate=False)`): no AI call.
- Tool **story_notes**: section-by-section notes (¶ ranges + 2–3 line summaries) + people up to the reader, generated
  on demand if missing (`story_state(generate=True)`); the agent then uses `read_book` on a range for exact words.
- Tested at P&P ¶400: "When did Darcy first insult Elizabeth…" → found and quoted the Meryton ball line ($0.0005);
  "Who is Charlotte Lucas?" → answered from memory, no tool ($0.0001).
