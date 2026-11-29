# AI agent ("hold to ask") — design draft

Status: **simple version built** (`/transcribe`, `/chat`: paragraph + message → streamed answer). Full agent design postponed (TODO). Prices checked 2026-11-28 (sources at the bottom).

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
