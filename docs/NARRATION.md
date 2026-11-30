# Narration — goal and plan (2026-11-29)

**Goal (user):** listening should feel like someone performing the story for you — expressive, human, fun, easy,
"like a good YouTube storyteller" — never a monotone voice reading words. Whatever it needs, we do it.
Music/sound can be switched off. Cost target on a rented cloud GPU: ≈ $0.10–0.20 per book (max $1).

## Today (cp-024/025)
`backend/scripts/narrate.py`: VoiceStudio (OmniVoice, cloned deep British male, seed 7, num_step 16) on the Mac;
short paragraphs batched (≤600 chars) and cut back per paragraph in the longest quiet stretch; faster-whisper word
timings; one clip + timings per paragraph (`narrations`). App: Listen plays clips with exact word highlight.
OmniVoice weights are CC-BY-NC → personal use only.

## Next: expressive narration (experiments after Men Without Women finishes)
1. **Director pass (LLM).** For each paragraph/line: who speaks (narrator or which character), feeling, intensity,
   pace, pause after. Characters get a consistent cast (distinct voices for main characters). Test bench:
   `docs/narration/test-story.md` (original 1½–2 min story with director's notes).
2. **Voices — blind listening test** on the test story, same story for every model:
   OmniVoice (now) · Chatterbox (MIT, emotion intensity) · IndexTTS 2.5 (emotion control, via VoiceStudio) ·
   CosyVoice 3 (Apache, instructions, via VoiceStudio) · Kokoro (Apache, tiny, stock voices).
   Models that take emotion/style get the director's notes. Judge: natural, expressive, characters distinct,
   pacing, not tiring after 10 minutes.
3. **Music & sound (sound-studio skill).** Per chapter/scene: mood + setting from the director pass → an original
   bed (piano, celesta, strings…) that follows the story's emotional turns; very sparse cues (a door bell, rain);
   ducked under speech, never louder than the voice. Separate track from the narration, so word highlighting is
   unaffected and the reader can turn music off.
4. **App:** music on/off + volume; narrator + music mixed live (two players).
5. **Cloud:** winner runs on a pay-per-second GPU (RunPod/Modal) — upload a book → narrated in ~15 min.
   Commercial launch needs a commercially licensed model (Chatterbox/Kokoro/CosyVoice/VoxCPM).
