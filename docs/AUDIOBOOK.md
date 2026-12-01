# Audiobook system — architecture (draft 2026-11-30)

**Goal (user):** any book a reader uploads becomes something like a movie without pictures:
- a narrator, plus **every character in their own consistent voice** (a woman speaking → her voice, the same voice
  every time she speaks);
- **expressive** delivery: angry, whispering, laughing or tense when the scene is;
- **music underneath that follows the story's mood**: tender piano for a quiet moment, a tense bed when it gets
  intense. The music is clearly audible, never louder than the voices, and the reader can turn it off;
- **fast and cheap like ingestion:** the first chapter is listenable within about 2 minutes of upload, the whole
  book in about 15–20 minutes; voice costs about $1–3 per book (one-off, shared by every reader).

The user liked the round-2 examples: character voices are "crazy good", **piano is the favourite**, ambient also
good, and the music should be louder than in round 1.

## Pipeline (one job per book, after ingestion)

```
 ingest (exists) ─► 1 UNDERSTAND ─► 2 CAST ─► 3 SCRIPT ─► 4 VOICE ─► 5 CHECK ─► 6 STORE ─► app plays voice + music
                        │                                                         ▲
                        └──────────────► 7 SCORE (music cues) ────────────────────┘
```
Stages 3–6 run **per chapter, in parallel, chapter 1 first**, so listening can start while the rest is being made.

### 1. Understand: the story bible (DeepSeek flash, all sections in parallel, ≈1 min, < $0.05)
This extends the existing section digest (`book_digest`, sections of about 12k characters). Each section also returns:
- `characters`: name, aliases ("Mr. Darcy", "Darcy", "Fitzwilliam"), gender, age (child / young / adult / old),
  personality and voice in a few words ("gruff, slow, Northern farmer").
- `scenes`: a paragraph range plus mood (tender, melancholy, hopeful, playful, tense, suspense, dread, action,
  grief, romance, triumph, neutral) and intensity 1–5.

The code merges these into one **story bible** per book (`book_cast`, `book_moods`), reusing the
people-merging logic that already exists. The story bible feeds stages 2 and 7, and the existing People and recap
features.

### 2. Cast (code + one LLM call)
- **Narrator:** one voice per book, chosen from the book's genre and tone (warm male, warm female, older storyteller).
  Later the reader can pick a different one.
- **Main characters** (most lines) each get a **distinct** voice that matches their gender, age and personality,
  from the provider's voice library or a designed voice. No two main characters share a voice.
- Needs from the provider (to be verified): enough **distinct voices across gender and age** (including children
  and old people), per-line emotion control, 20–50 parallel requests. The multi-voice sample the user loved was
  made with OmniVoice voice design, not with the hosted voice.
- **Minor characters** share a small pool of voices by gender and age.
- The cast is saved once (`book_cast.voice_id`), which keeps voices **consistent across the whole book**.

### 3. Script: who says what, and how (DeepSeek flash, per chapter in parallel)
- **Code** splits each paragraph into narration and quoted speech (“…”, "…", ‘…’, and dashes for some books). The
  text itself is never rewritten by an AI, so it can't be corrupted.
- **The LLM only labels the pieces:** for each quote, the speaker (from the cast, using the last few paragraphs to
  follow "he said / she replied" and turn-taking); for each piece, emotion, intensity, pace, and the pause after it.
  It outputs ids and labels, not text, so output is small: fast and cheap.
- Validation: unknown speakers fall back to the narrator, and labels are checked against the cast.
- **This is the riskiest stage:** a wrong voice on a line is worse than one narrator for everything. **Gate:** check
  real chapters by hand (Drive My Car, Pride and Prejudice) before any bulk synthesis, and measure attribution
  accuracy. Low-confidence lines get the narrator.
- Result: `segments` per paragraph: `[{from, to, speaker, emotion, intensity, pace, pause_after}]`.

### 4. Voice: synthesis through a provider adapter
- `synthesize(text, voice, style) -> audio (+ word timings if the provider has them)`. One adapter per provider,
  so we can switch or mix providers (see "Voice choice"). Style comes from stage 3: emotion tags or instructions,
  depending on what the model supports.
- Narrator runs are joined up to about 600 characters for natural flow (as `narrate.py` does today). Each dialogue
  line is generated in its character's voice. Previous and next text are passed as context where the provider
  supports it, so the tone carries over between lines.
- **Many requests in parallel** (20–50), ordered by reading position: chapter 1 is done in about 1–2 minutes.
- **Cache** by hash(text + voice + style + model): re-runs and fixes only pay for what changed.

### 5. Check: word timings + automatic QA
- **Word timings are required** (the app highlights each word as it is spoken). They come from the provider's
  timestamps where it has them; otherwise from alignment on a GPU next to the TTS. faster-whisper on a 1 GB Fly
  CPU can't keep up with about 10 h of audio in 15 minutes. This is a **provider selection criterion**.
- Compare each clip with the text, using the timings or a back-transcription. This catches
  skipped words, repeated words and invented words, which expressive models sometimes produce. Bad clips are
  retried once with another seed, then flagged.
- Normalise loudness (voices at −18 LUFS) and trim silence to the script's pause lengths.

### 6. Store (extends today's `narrations` table)
- Still one clip per paragraph (the app's gapless queue and word highlighting keep working). Inside a clip, the
  segments are joined, and `words` keeps the word timings; a new `speakers` column holds the segment spans, so the
  app can show who is talking.
- **Shared across readers:** narration is keyed by the book's content hash, not by who uploaded it. Two readers
  uploading the same book pay once; today's paths are per owner, so this needs changing.
- `narration_jobs` table: status, progress per chapter, cost, provider and version. A book can be re-voiced later
  with a better model, and the app plays the newest complete version.

### 7. Score: music that follows the mood
- **A library of original beds, composed once** with sound-studio and reused across books. There's no per-book
  music cost and the quality stays high. About 16–24 beds, grouped by mood × intensity, each a 2–3 minute seamless
  loop. **Piano is the main family** (the user's favourite): tender, melancholy, hopeful, playful, tense,
  suspense, grief, romance. Ambient covers night, travel, mystery and calm. A few darker or pulse beds cover
  action and dread.
- Code turns the scene moods from stage 1 into **music cues**: paragraph range → bed and level. It smooths them
  (no bed shorter than about 45 s, no flip-flopping), changes beds only at scene or paragraph boundaries with a
  4–6 s crossfade, and leaves some scenes silent (breathing room).
- **Level:** by default the music sits about 10–12 dB under the voice while people talk (round 2 "medium" to
  "clear"), rises a few dB in pauses, and follows a music volume slider and on/off switch in the app.

### 8. App playback
- The voice uses the current gapless queue (unchanged). A **second player** plays the music cues: it loops the
  bed, crossfades at cue changes, and ducks gently while someone speaks. We know exactly when speech plays from
  the timings, so no audio analysis is needed on the device.
- Lock screen, AirPods, speed and Talk mode keep working. At speeds other than 1× only the voice speeds up; the
  music doesn't.

## Speed and cost per book (≈500k characters, ≈10 h of audio)
| Stage | Where | Time | Cost |
|---|---|---|---|
| Understand + script | DeepSeek flash, parallel | 2–4 min | < $0.10 |
| Voice | hosted API (20–50 parallel) or serverless GPUs | 10–15 min (chapter 1: 1–2 min) | voice choice below |
| Check | Fly worker CPU (or provider timestamps) | in parallel with voice | ≈ $0 |
| Music | library; cues are code | instant | $0 |

## Voice choice (decide with the user; research in progress)
- **Hosted, premium** (e.g. the HeyGen Turbo / Vincent quality): about $4 per 1M characters, so **about $2 per
  book**; nothing to run.
- **Open source on rented GPUs** (Modal/RunPod per-second billing): possibly $0.10–0.50 per book, but must have a
  commercial licence (OmniVoice is non-commercial: personal use only).
- **Hybrid:** a premium narrator plus cheaper character voices, or the other way round.
The adapter in stage 4 makes this a configuration choice, not a rewrite.

## Where it runs
- Orchestration runs on the existing **Fly worker** group: a new job kind `narrate`, autoscaled like ingestion, with
  Discord alerts on failure.
- Hosted voices are called from the Fly workers. Open-source voices run as a Modal/RunPod function (TTS + alignment
  on GPU), called by the worker.
- Storage and tables are in Supabase as today: `book-assets/{owner}/{book}/audio/{version}/{n}.m4a` and
  `music/{bed}.m4a` (shared).

## Build order
1. Story bible (characters with gender/age/voice; scene moods) + cast + script for one book, checked by hand on
   Drive My Car and Pride and Prejudice: are the right lines going to the right people?
2. Provider adapter + synthesis + QA + store, as a Fly `narrate` job (chapter 1 first).
3. Music library (piano family first) + cues + the app's music player with ducking, volume and on/off.
4. Whole-book run end to end; measure time and cost; listen.

## Status — built 2026-11-30 (measured)
**Voice:** Fish Drama 3, full FP8 checkpoint (never int4), served by SGLang-Omni on a rented Runpod GPU. Boot script
`backend/gpu/drama3_boot.sh` (publishes its log on :8001; pod self-destructs with its pod-scoped key after
`POD_MAX_MINUTES` or 10 idle minutes). Pre-built server image: `backend/gpu/Dockerfile` → GitHub Actions
`drama3-image` → GHCR. **First build failed (2026-11-30): the free runner ran out of disk** — the base image
(`hongccc/sglang-omni:dev`) is ~19 GB compressed / ~40 GB unpacked. Next try: a slimmer image FROM an NVIDIA CUDA
runtime base, or a bigger runner. Not needed for secure-cloud pods (boot 3.7–8 min); it matters for flaky community hosts.

**Men Without Women (7 stories, 1,445 paragraphs, 347k characters)**, `backend/scripts/audiobook.py` from the Mac:
- director: whole book in 27 s (DeepSeek, cents); casts 2–7 characters per story, first-person stories detected.
- voices: 21 characters designed (OmniVoice, local, 2 min). Narrator = deep British (voice-samples/narrator-ref.wav).
- GPU: secure H100, healthy after 3.7 min (image cached on host; 8 min when not); chapter 1 + gate (14/14) then the
  rest: 2,415 lines, 6.8 h audio in 8.3 min of synthesis (40–51× real time). Session 12.3 min ≈ **$0.76**.
- ⇒ a 500k-character book ≈ $1.10 on secure H100, ≈ $0.70 on community H100.
- old OmniVoice narration kept as `narrations.voice = 'omnivoice-m1'` (restore = copy back to 'narrator-m1').

**Automatic narration for uploads (server):** `backend/app/narration.py` + `narration_jobs` table
(`supabase/migrations/20261130000011_narration_jobs.sql`). A processed book is queued (AUTO_NARRATE=1); the Fly worker
claims it after the ingest queue is empty: director → cast from the voice library (`backend/app/voice_library.json`,
38 designed voices + narrator, clips in Storage `book-assets/library/voices/`) → one secure GPU session (chapter 1
first, quality gate) → per paragraph word timings (faster-whisper base.en on the worker's CPU, performance-4x) →
Storage + `narrations`. Caps: NARRATE_BOOK_CAP_USD (3), NARRATE_DAILY_CAP_USD (16). A narration failure never marks
the book failed; Discord alert.

**Style** (NARRATE_STYLE, default `subtle`, from 2026-11-30): the director writes understated directions — the
narrator a calm, even storyteller with at most a light touch of mood, characters natural and understated — and
`soften()` strips intense words ("shouting", "sobbing", "very"…) and keeps [sighs]/[laughs]-style tags only when the
text says so. `dramatic` is the earlier style (every line acted to the moment); books narrated before stay as they
are. A/B/C sample: Desktop `HelloBook-Men-Without-Women-full-cast/expression-A-B-C.m4a`. Workers claim through
`claim_narration_job_v2` (migration …14); the old function claims nothing, so a worker on older code never starts a
new book.

**Word timings on the GPU** (from 2026-11-30): the pod also runs a speech recognizer (faster-whisper small.en,
float16) on :8002 — installed in its own venv while the voice model downloads, started once the voice server is up
(drama3_boot.sh; CPU fallback on the pod if CUDA libraries fail). `_finish` sends each paragraph's m4a there, 8
paragraphs at a time (`Transcriber`, FINISH_PARALLEL); if the service isn't reachable it uses the worker's CPU model
as before. The pod stays up while a book's timings use it, then the grace period. A book is ready a few minutes after
its voice work instead of hours.

**One warm GPU for the queue** (migration `…13_narration_one_gpu.sql`): only one job is in its GPU half at a time.
When a book's voice work ends, the pod goes straight to the next queued book while the finished book's word timings
run in the background. With nothing queued, the pod stays warm for POD_GRACE_SECONDS (300) so a book uploaded just
after doesn't pay for a fresh boot (~6 min, ~$0.45), then it is deleted. A worker without the warm pod doesn't claim
while another worker's job heartbeated in the last grace + 2 min. Each job records the pod it used (`pod_id`).

**Gaps:** a paragraph without narration (skipped by the timing check, or a failed job) is read in the app by the
device's own voice: AVSpeechSynthesizer writes it to a temporary file, and each word's start is how much audio was
written when the voice reported the word, so it plays in the same queue with the word highlight (user, 2026-12-01).

**Known limits / next:**
- The voice library and character voices are OmniVoice designs (CC-BY-NC): regenerate with a commercial designer
  (Qwen3-TTS VoiceDesign, Apache, same SGLang-Omni) before a public launch.
- Fish Drama 3 licence: "Hosted Service" clause — ask Fish (business@fish.audio) before launch.
- Word timings on the GPU pod instead of the worker CPU would cut a book's finish time.
- Mood-following music (library of beds + cues); today the app has one piano loop, off by default.
