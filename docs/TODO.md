# TODO

## App — agreed order (2026-11-29)
- [x] Background listening + lock screen / Control Centre (cover, chapter, play/pause, non-draggable chapter progress) + AirPods: press = play/pause, double press = ask AI hands-free with the app open (answer on screen; no device voice; locked → nothing)
- [x] "Previously…" recap card after 12 h away (+ "Story so far" in Contents)
- [x] Who's who — Contents tab "People" (characters met so far, spoiler-free)
- [x] Meaning on a character's name → their People card ("Who is this?" + Ask AI about them); "Bennet" shows every Bennet
- [x] Easy English pill at the reading line (simpler version under the paragraph; on/off in Aa)
- [x] Bookmarks (top bar icon; Contents tab "Bookmarks"). No highlights.
- [x] Talk mode: voice conversation with Vincent (HeyGen Turbo via OpenRouter), pause 1.2 s to send (was: say "done"), interrupt by talking, AirPods double press (cp-027)
- [x] ✦ hold-to-talk + slide up to lock; word pronunciation with Vincent; gapless narration (cp-027)
- [x] Full-cast expressive narration (Fish Drama 3 on Runpod, AI director) — Men Without Women done 2026-11-30 (≈$0.76)
- [ ] **Deploy automatic narration** (code + tests done, `backend/app/narration.py`): needs the user's OK to run `fly deploy --remote-only` (blocked overnight by the permission check). Runpod key is staged as a Fly secret.
- [ ] Pre-built GPU server image: first GitHub build ran out of disk (base image ~40 GB) — slimmer image or bigger runner
- [ ] Voice library + character voices are OmniVoice (non-commercial) designs → regenerate with Qwen3-TTS VoiceDesign before launch; ask Fish about the "Hosted Service" clause
- [ ] Word timings on the GPU pod (faster than the worker CPU)
- [ ] Mood-following music (library of beds + cues); app has one piano loop, off by default
- [x] Words practice — swipe cards (right = know it, left = still learning; tap flips; Vincent says the word; still-learning words first next time)
- [x] Words v2 built (docs/WORDS.md): bundles from the user's book, swipe feed, word page, 3 stages, AI cards, Vincent talks, reading underline — local, not pushed yet
- [ ] Words widget: on branch `widget`; needs bundle ID + App Group registered by the user first
- [ ] VERY END: Sign in with Apple + account recovery (before anyone else uses the app); rotate keys pasted in chat (incl. the Runpod key)

## Ingestion
- [ ] ~~Novels without AI~~ — skipped (2026-11-29). label plain prose pages with code rules only; send to DeepSeek only pages the rules are unsure about. Needs careful testing on the suite (target: novels ≈ free).
- [ ] Two-column papers (BERT test 91/111): bold run-in paragraphs, inline formula regions, references across columns, tables without ruling lines.
- [ ] NASA p20: body text and photo caption side by side merged into one line by PyMuPDF.
- [ ] Word math: test a Word PDF with equations in running text (need sample); formula grids in table cells.
- [ ] Look at full-book validator flags on Lessons of History: very_long_paragraph, possible_broken_hyphen, toc_headings_not_found.
- [ ] Optional: schedule ingestion off-peak (DeepSeek half price) when the user doesn't need the book immediately.
- [x] Heading levels: outline matching bug fixed ('Attention' matched '4 Why Self-Attention'); scorer now checks levels.
- [ ] LLM labels vary slightly between runs (±1–2 scenes) — consider voting or caching.

## Backend
- [ ] **Discord alerts** (code done 2026-11-29, `backend/app/notify.py`): failed book processing, server errors (500), AI chat failures, picture failures/limit, autoscaler problems, API start. Same bot as job-apply. **Waiting for:** a #bookreader channel ID → then copy the bot token from job-apply into Fly secrets `DISCORD_BOT_TOKEN` + `DISCORD_CHANNEL_ID`.
- [ ] Optional: free external uptime check on https://bookreader-api.fly.dev/health (the server can't report its own total outage).
- [x] Hosted on Fly.io (account codepraxis98@gmail.com), app `bookreader-api`, region sjc: https://bookreader-api.fly.dev — e2e 25/25 live.
- [x] Queue + scaling: process groups `app` (API, 512 MB) and `worker` (1 GB); scale with `fly scale count worker=N`. Full 479-page novel: 24.5 s on one worker.
- [x] Autoscaling (2026-11-29): workers stop after 60 s idle (no cost); the API starts stopped workers when books are queued (Fly Machines API, app-scoped deploy token `FLY_API_TOKEN`, expires 2027-11-29). Max workers = `fly scale count worker=N` (now 2). Tested: 2 books → 2 workers started in 11 s → done in 18 s / 31 s.
- [ ] Your Mac's IPv6 can't reach Fly (IPv4 fine) — not a server issue; note when testing.
- [x] e2e against hosted Supabase (2026-11-28): 25/25 checks + live transcribe/chat/images saved to real DB/storage.
- [x] Supabase region: **us-west-2 (Oregon)** — kept by choice (2026-11-28). Host the backend in a US-West region too, close to the database.
- [ ] Offline cache of books on device (app side).

## Sign-in — Apple/Google skipped for now (2026-11-29); add before other users
- [ ] **Sign in with Apple + Google** via Supabase Auth (backend needs no change — it accepts any Supabase user token).
  - Apple: Apple Developer → Sign in with Apple capability + Services ID/key → Supabase → Authentication → Providers → Apple. App: AuthenticationServices → `supabase.auth.signInWithIdToken(provider: .apple, idToken, nonce)`.
  - Google: Google Cloud OAuth client IDs (iOS + web) → Supabase → Providers → Google. App: GoogleSignIn SDK → `signInWithIdToken(provider: .google, …)`.
  - App Store rule: offering Google sign-in requires also offering Sign in with Apple.

## AI agent
- [ ] **Design the full agent architecture** (discuss together): tools (read nearby paragraphs, search book without spoilers, outline, past chats), memory/summaries, when to use images, model choice. Current version is deliberately simple: paragraph in focus + message → answer.
- [x] Images: `POST /images` default **FLUX.1 schnell, 4 steps**, 1024², ~2.3 s, ~$0.0006/image, ~170 free/day (chosen 2026-11-28). `explain` mode: DeepSeek writes a text-free scene first.
- [ ] **Better images later:** switch to FLUX.2 [klein] 9B (`IMAGE_MODEL=flux-2-klein-9b`, $0.015/image, handles multi-part/abstract scenes) for paid app users (Cloudflare Workers Paid is now active, so it's just `IMAGE_MODEL=flux-2-klein-9b` or per-request `model`).
- [x] `/images` re-tested live after Cloudflare Workers Paid upgrade (2026-11-28): ~3.6–4.1 s incl. DeepSeek scene, ~$0.0007/image.
- [ ] Let the agent decide when to draw an image (part of the agent design); for now the app calls /images explicitly.
- [ ] ~~Marathi speech-to-text quality~~ — skipped for now (2026-11-29). Notes: DeepSeek ASR chosen 2026-11-28; not in its official list; synthetic test mostly right (~5 misspelt words). Test real Marathi + Hinglish clips; fallback candidates: Sarvam AI (Indian languages), ElevenLabs Scribe, Whisper.
- [ ] Hinglish transcripts come back fully in Devanagari (English words transliterated) — decide if OK.
- [x] Spoken answers — Talk mode with Vincent (HeyGen Turbo); no device voice at all (user, 2026-11-29). Earlier notes (2026-11-28/29). Options noted: Apple (free, Hindi, no Marathi), Gemini Flash-Lite TTS, Sarvam, ElevenLabs.

## App
- [x] Read scenes in pages (BookLoader pages 1000 rows).
- [ ] Check Supabase plan upload limit vs MAX_PDF_MB.
- [x] Redesign reading UI as continuous reading (D16).
